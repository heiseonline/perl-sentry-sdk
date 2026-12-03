package Plack::Middleware::SentrySDK;
use Sentry::Base 'Plack::Middleware';

use Plack::Middleware::SentrySDK::Body ();
use Plack::Util                        ();
use Sentry::Integration::DieHandler    ();
use Sentry::Scope                      ();
use Sentry::SDK                        ();
use Sentry::Try                        qw(try_catch);
use Sentry::Web::Request               qw(guarded);
use Sentry::Web::RequestData::Env      ();

Sentry::Base::hide_from_carp(__PACKAGE__);

use constant _HTTP_INTERNAL_SERVER_ERROR => 500;
use constant _MECHANISM => { type => 'auto.http.plack', handled => 0 };

# Options given to `enable` initialize the SDK, once, when the application
# is built: in the parent process of preforking servers
sub prepare_app ($self) {
  my %options = map { ($_ => $self->{$_}) } grep { $_ ne 'app' } keys $self->%*;
  Sentry::SDK->init(\%options) if %options;
  return;
}

sub call ($self, $env) {

  # Mounted twice (e.g. by the application and by the server's
  # configuration), the outer one serves the request
  return $self->app->($env) if $env->{ +__PACKAGE__ };
  $env->{ +__PACKAGE__ } = 1;

  return Sentry::Web::Request->in_scopes(sub ($) {
    my ($request, $response);
    guarded(sub {
      my $data = Sentry::Web::RequestData::Env->new(environment => $env);
      $request = Sentry::Web::Request->begin(
        data   => $data,
        name   => ($env->{REQUEST_METHOD} // 'GET') . ' ' . $data->path,
        source => 'url',
      );
    });
    return $self->app->($env) if !$request;

    # Servers like plackup in development wrap the application in a die
    # handler of their own
    $response = try_catch(
      sub {
        Sentry::Integration::DieHandler->in_front(sub { $self->app->($env) });
      },
      sub ($error) {
        guarded(sub { _fail($env, $request, $error) });
        die $error;
      }
    );

    # A streaming response calls back after the scopes have been left
    return Plack::Util::response_cb(
      $response,
      Sentry::Scope->bind_scopes(sub ($res) {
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
  Sentry::Scope->get_current_scope->capture_exception($error,
    { mechanism => { _MECHANISM->%* } })
    if !$request->failed;
  $request->fail->finish(_HTTP_INTERNAL_SERVER_ERROR);
  return _release_after_response($env, $request)
    // $request->release_before_response;
}

# The transaction ends with the status once the application has answered.
# Sending waits until the server has written the response: until its
# cleanup phase if it has one (psgix.cleanup), else until it closes the body.
sub _responded ($env, $request, $res) {
  guarded(sub { $request->finish($res->[0]) });
  return if _release_after_response($env, $request);

  if (@$res > 2) {
    $res->[2] = Plack::Middleware::SentrySDK::Body->new(
      body     => $res->[2],
      on_close => sub {
        guarded(sub { $request->release });
      },
    );
    return;
  }

  # A writer: release when the application closes it
  return sub ($chunk) {
    guarded(sub { $request->release }) if !defined $chunk;
    return $chunk;
  };
}

sub _release_after_response ($env, $request) {
  return undef if !$env->{'psgix.cleanup'};
  push $env->{'psgix.cleanup.handlers'}->@*, sub (@) {
    guarded(sub { $request->release });
  };
  return 1;
}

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
L<Sentry::SDK/"SCOPES">) and gets a transaction (op C<http.server>, named
after method and path with ids and tokens replaced by C<*>, source C<url>, ending with the HTTP status of the
response). Exceptions of the application are captured as unhandled
(mechanism C<auto.http.plack>) and rethrown; the transaction then ends with
C<internal_error>. Frameworks instrumented on their own
(L<Mojolicious::Plugin::SentrySDK>, L<CGI::Application>) adopt the request:
they rename the transaction, and no second one is started.

Options given to C<enable> initialize the SDK (see L<Sentry::SDK/"init">)
when the application is built. Without options, initialize it yourself
before.

Events captured during the request are held back and sent once the server
has written the response: in its cleanup phase if it supports
C<psgix.cleanup>, otherwise when it closes the response body. For streaming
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

=cut
