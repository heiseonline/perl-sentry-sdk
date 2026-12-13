package Plack::Middleware::SentrySDK;
use Sentry::Internal::Base 'Plack::Middleware';

use Sentry::Internal::Plack::Body                  ();
use Plack::Util                                    ();
use Sentry::Internal::Guard                        ();
use Sentry::Internal::HttpStatus                   qw(INTERNAL_SERVER_ERROR);
use Sentry::Integration::DieHandler                ();
use Sentry::Internal::Runtime                      qw(PSGI);
use Sentry::Scope                                  ();
use Sentry::Scope::Context                         ();
use Sentry::SDK                                    ();
use Sentry::Internal::Stacktrace                   ();
use Sentry::Internal::Unhandled                    ();
use Sentry::Instrumentation                        qw(guarded guarded_callback);
use Sentry::Instrumentation::Web::Request          qw(http_transaction_name);
use Sentry::Instrumentation::Web::RequestData::Env ();
use Sentry::Internal::TransactionSource            ();

# What init loads, before preforking servers fork their workers: an
# application initializing the SDK in each worker would load it once per
# worker
require Sentry::Client;

Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# call is called through the closure of Plack::Component->to_app: a
# layer, see Sentry::Integration::HiddenFrames
Sentry::Internal::Stacktrace->register_frame_filter(
  __PACKAGE__,
  kind  => Sentry::Internal::Stacktrace::SDK_CODE,
  layer => ['call']
);

# Of its root spans and the exceptions it captures
sub origin ($self) {'auto.http.plack'}

# Options given to `enable` initialize the SDK, once, when the application
# is built: in the parent process of preforking servers
sub prepare_app ($self) {
  my %options = map { ($_ => $self->{$_}) } grep { $_ ne 'app' } keys $self->%*;
  Sentry::SDK->init(\%options) if %options;

  # Also the parent process of preforking servers, which serves no request
  Sentry::Internal::Runtime->runs_web_application;
  return;
}

sub call ($self, $env) {

  # Mounted twice (e.g. by the application and by the server's
  # configuration), the outer one serves the request
  return $self->app->($env) if $env->{ +__PACKAGE__ };
  $env->{ +__PACKAGE__ } = 1;

  return Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
    my ($request, $response);
    guarded(sub {
      # Not under CGI (Plack::Handler::CGI)
      Sentry::Internal::Runtime->serves_requests(PSGI)
        if !$env->{'psgi.run_once'};

      my $data = Sentry::Instrumentation::Web::RequestData::Env->new(
        environment => $env);
      $request = Sentry::Instrumentation::Web::Request->begin(
        data   => $data,
        name   => http_transaction_name($env->{REQUEST_METHOD}, $data->path),
        source => Sentry::Internal::TransactionSource::URL,
        origin => __PACKAGE__->origin,
      );
    });
    return $self->app->($env) if !$request;

    # Servers like plackup in development wrap the application in a die
    # handler of their own
    $response = Sentry::Internal::Guard->capturing(
      sub {
        Sentry::Integration::DieHandler->in_front(sub { $self->app->($env) });
      },
      sub ($failed, $error) {
        guarded(sub { _fail($env, $request, $error) }) if $failed;
      }
    );

    # A delayed response and its writer are called after the scopes have
    # been left: what the application does there (and in the callbacks of
    # an event loop it sets up there) belongs to the request all the same
    $response = Sentry::Scope::Context->bind($response)
      if ref $response eq 'CODE';
    return Plack::Util::response_cb(
      $response,
      Sentry::Scope::Context->bind(sub ($res) {
        return _responded($env, $request, $res);
      })
    );
  });
}

# Frameworks instrumented on their own failed the request already. Without
# a cleanup phase the events are sent before the server answers with its
# error page: held back until another request, they would come late or be
# lost with the process.
sub _fail ($env, $request, $error) {
  Sentry::Internal::Unhandled->capture($error, __PACKAGE__->origin)
    if defined $error && !$request->failed;
  $request->fail->finish(INTERNAL_SERVER_ERROR);
  return _release_after_response($env, $request)
    // $request->release_before_response;
}

# The request's span ends with the status once the application has answered.
# Sending waits until the server has written the response: until its
# cleanup phase if it has one (psgix.cleanup), else until it closes the body.
sub _responded ($env, $request, $res) {
  guarded(sub { $request->finish($res->[0]) });
  return if _release_after_response($env, $request);

  if (@$res > 2) {
    guarded(sub { _set_content_length($env, $res) });
    $res->[2] = Sentry::Internal::Plack::Body->new(
      body     => $res->[2],
      on_close => sub {
        guarded_callback(sub { $request->release });
      },
    );
    return;
  }

  # A writer: release when the application closes it
  return sub ($chunk) {
    guarded_callback(sub { $request->release }) if !defined $chunk;
    return $chunk;
  };
}

# Without it the client sees the end of the response only once the server
# closed the body (last chunk of HTTP/1.1, closed connection of HTTP/1.0),
# so it would wait for sending. As Plack::Middleware::ContentLength does.
sub _set_content_length ($env, $res) {
  return
    if ($env->{REQUEST_METHOD} // '') eq 'HEAD'
    || Plack::Util::status_with_no_entity_body($res->[0]);

  my $headers = Plack::Util::headers($res->[1]);
  return
    if $headers->exists('Content-Length')
    || $headers->exists('Transfer-Encoding');

  my $length = Plack::Util::content_length($res->[2]) // return;
  $headers->push('Content-Length' => $length);
  return;
}

sub _release_after_response ($env, $request) {
  return undef if !$env->{'psgix.cleanup'};
  push $env->{'psgix.cleanup.handlers'}->@*, sub (@) {
    guarded_callback(sub { $request->release });
  };
  return 1;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Plack::Middleware::SentrySDK - Sentry for PSGI applications

=head1 SYNOPSIS

  # app.psgi
  use Plack::Builder;

  builder {
    enable 'SentrySDK', dsn => '...', traces_sample_rate => 0.1;
    $app;
  };

=head1 DESCRIPTION

Every request runs in its own isolation and current scope (see
L<Sentry::SDK/"SCOPES">) and gets a root span (op C<http.server>, named
after method and path with ids and tokens replaced by C<*>, source C<url>, ending with the HTTP status of the
response). Exceptions of the application are captured as unhandled
(mechanism C<auto.http.plack>) and rethrown; the span then ends with the
status C<error>. Frameworks instrumented on their own
(L<Mojolicious::Plugin::SentrySDK>, L<CGI::Application>) adopt the request:
they rename it, and no second span is started.

Sentry clusters names of source C<url> into patterns itself, also where
the middleware leaves a part (e.g. slugs: C</articles/*>). To group by
route regardless, name the request after it with
C<< Sentry::SDK->set_transaction_name($route, 'route') >> (see
L<Sentry::SDK/"set_transaction_name">): Sentry groups performance data by
the names of the requests' spans.

Options given to C<enable> initialize the SDK (see L<Sentry::SDK/"init">)
when the application is built. Without options, initialize it yourself
before.

Under servers that run the application for many requests (all but
L<Plack::Handler::CGI>, whose C<psgi.run_once> is true), events are
handed to a sender process and sent from there: neither the response nor
the worker waits for Sentry (see L<Sentry::SDK/"SENDING">,
L<Sentry::SDK/"background_sender">).

Without sender process, events captured during the request are held back
and sent once the server has written the response: in its cleanup phase if it supports
C<psgix.cleanup>, otherwise when it closes the response body. So that the
client need not wait for that, the middleware then adds a
C<Content-Length> header to responses whose length is known (array bodies
and real files), as L<Plack::Middleware::ContentLength> does; without it,
the end of the response (the last chunk, or the closed connection) would
only follow the closed body. Middleware outside of it that changes the
body must adjust C<Content-Length>, as Plack's own does. For streaming
responses without C<psgix.cleanup>, they are sent when the application
closes the writer, which may delay the end of the response. If the
application dies and the server has no cleanup phase, they are sent before
the exception is rethrown: the server's error page waits for Sentry at
most C<http_timeout> seconds in all. A request to Sentry still running then
is cut off; events not yet sent follow later (see L<Sentry::SDK/"SENDING">).

The request data of events contains method, URL, query string, headers and
cookies. The middleware never reads the input stream, which belongs to the
application: the body is added once a framework instrumented on its own
adopted the request.

=head1 METHODS

=head2 call, prepare_app

See L<Plack::Middleware>.

=head2 origin

C<auto.http.plack>: the origin of its root spans and the mechanism of the
exceptions it captures.

=cut
