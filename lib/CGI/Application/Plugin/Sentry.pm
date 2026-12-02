package CGI::Application::Plugin::Sentry;
use Sentry::Base;

use CGI::Application                          ();
use CGI::Application::Plugin::Sentry::Request ();
use Data::Dumper                              ();
use Sentry::DataScrubber                      ();
use Sentry::Integration::Patcher              ();
use Sentry::Logger                            qw(logger);
use Sentry::Options                           ();
use Sentry::Scope                             ();
use Sentry::SDK                               ();
use Sentry::Transport::Queue                  ();
use Sentry::Try                               qw(try_catch);

use constant { _HTTP_OK => 200, _HTTP_FOUND => 302, };

use constant _FORM_CONTENT_TYPE =>
  qr{\A(?:application/x-www-form-urlencoded|multipart/form-data)\b}i;
use constant _JSON_CONTENT_TYPE => qr{\Aapplication/(?:[\w.-]+\+)?json\b}i;

# Registered at load time, as applications often load plugins without
# calling import (`use ... qw()`). Callbacks of the object run before those of
# any class, so the request is started before cgiapp_prerun.
CGI::Application->add_callback(init => \&_add_request_callbacks);

# CGI::Application has no hook around a request, but run() is one. Wrapping
# it restores the scopes of the process however the request ends. Installed
# once: Patcher::restore_all() removes it for good.
Sentry::Integration::Patcher::around('CGI::Application', 'run', \&_run,
  __PACKAGE__);

sub _run ($orig, $c, @args) {

  # The events of the request are sent when run() has printed the response,
  # however it is left. An exit() in teardown leaves sending to the exit.
  my $hold = Sentry::Transport::Queue->hold;

  my $response = Sentry::Scope->with_isolation_scope(sub ($) {
    return try_catch(
      sub { $orig->($c, @args) },
      sub ($error) {
        _end_failed_request($c, $error);
        die $error;
      }
    );
  });

  # The client gets the response printed so far while the events are sent.
  # (A tied STDOUT, as of mod_perl, flushes on print with $| set.)
  STDOUT->printflush;
  return $response;
}

sub _add_request_callbacks ($c, @) {
  $c->add_callback(prerun   => \&_prerun);
  $c->add_callback(error    => \&_error);
  $c->add_callback(teardown => \&_teardown);
  return;
}

sub _prerun ($c, $rm) {
  _guarded(sub {
    _init_once($c->param('sentry_options'));
    $c->{ +__PACKAGE__ } = CGI::Application::Plugin::Sentry::Request->start(
      app          => $c,
      name         => ($c->query->request_method // 'GET') . " $rm",
      runmode      => $rm,
      request_data => _lazy_request_data($c->query),
    );
  });
}

# Runs before error_mode, which may still turn the error into a response.
# Without error_mode, run() dies right afterwards.
sub _error ($c, $error) {
  _guarded(sub {
    _capture_unhandled($error);
    my $request = $c->{ +__PACKAGE__ } or return;
    $request->failed(1);
  });
}

# Exceptions outside of run modes (e.g. in cgiapp_prerun) reach neither the
# error nor the teardown callback. Those of run modes were captured already.
sub _end_failed_request ($c, $error) {
  my $request = delete $c->{ +__PACKAGE__ };
  _guarded(sub {
    _capture_unhandled($error) if !$request || !$request->failed;
    return                     if !$request;
    $request->failed(1);
    $request->finish;
  });
  return;
}

sub _capture_unhandled ($error) {
  Sentry::Scope->get_current_scope->capture_exception($error,
    { mechanism => { type => 'auto.http.cgi_application', handled => 0 } });
  return;
}

sub _teardown ($c) {
  my $request = delete $c->{ +__PACKAGE__ } or return;
  _guarded(sub { $request->finish(_http_status($c)) });
}

# Persistent processes (FastCGI, mod_perl) run cgiapp_init for every request.
# The environment counts, too: FastCGI servers may pass SENTRY_* variables
# per request. Data::Dumper doesn't tell code references apart: callbacks
# recreated per request (closures over the application object) only replace
# those of the client.
{
  my $initialized_with;

  sub _init_once ($options) {
    # Every application of the process gets the plugin. One without options
    # must not replace the client of another one, nor one the application
    # initialized itself, but may use SENTRY_DSN.
    return
      if !defined $options
      && (defined $initialized_with || Sentry::Scope->get_client->is_active);
    $options //= {};

    my $dump = _dump(Sentry::Options->with_env($options));
    if (defined $initialized_with && $dump eq $initialized_with) {
      Sentry::Scope->get_client->update_callbacks($options);
      return;
    }

    Sentry::SDK->init($options);
    $initialized_with = $dump;
  }
}

sub _dump ($data) {
  local $Data::Dumper::Indent   = 0;
  local $Data::Dumper::Sortkeys = 1;
  local $Data::Dumper::Terse    = 1;

  # The XS version quotes numbers depending on how they were used last
  local $Data::Dumper::Useperl = 1;

  return Data::Dumper::Dumper($data);
}

# The HTTP status and whether the application set it; nothing if the
# application prints its headers itself
sub _http_status ($c) {
  my $type = $c->header_type;
  return () if $type eq 'none';

  my %props    = $c->header_props;
  my ($status) = map { $props{$_} } grep {/\A-?status\z/i} keys %props;
  my ($code)   = ($status // '') =~ /\A\s*(\d{3})/;
  return ($code, 1) if defined $code;

  return ($type eq 'redirect' ? _HTTP_FOUND : _HTTP_OK, 0);
}

# A failing SDK must not change what the application does
sub _guarded ($cb) {
  try_catch($cb, sub ($error) { logger->error("Sentry::SDK failed: $error") });
  return;
}

# Collecting the request data parses and scrubs the body. Most requests send
# neither an error nor a sampled transaction, so do it on demand, once. A
# failure costs the request data, not the event.
sub _lazy_request_data ($query) {
  my $data;
  return sub {
    $data //= try_catch(
      sub { _request_data($query) },
      sub ($error) {
        logger->error(
          "Sentry::SDK failed to collect the request data: $error");
        return {};
      }
    );
  };
}

sub _request_data ($query) {
  my $scrubber     = Sentry::DataScrubber->from_current_client;
  my %query_string = map { ($_ => _single_or_list([$query->url_param($_)])) }
    grep {defined} $query->url_param;
  my %headers = map { ($_ => $query->http($_)) } $query->http;

  return {
    url          => $scrubber->url($query->url(-path_info => 1)),
    method       => $query->request_method,
    query_string => $scrubber->params(\%query_string),
    data         => _body($query, $scrubber),
    cookies      =>
      $scrubber->cookies({ map { ($_ => $query->cookie($_)) } $query->cookie }),
    headers => $scrubber->headers(\%headers),
    env     => $scrubber->env(\%ENV),
  };
}

# Like the official SDKs: form parameters and JSON only, never raw bodies
sub _body ($query, $scrubber) {
  my $method = uc($query->request_method // 'GET');
  return undef if $method eq 'GET' || $method eq 'HEAD';

  my $content_type = $query->content_type // '';

  # CGI keeps other bodies as a whole in POSTDATA, PUTDATA or PATCHDATA
  return $scrubber->json_body(scalar $query->param("${method}DATA"))
    if $content_type =~ _JSON_CONTENT_TYPE;

  return undef unless $content_type =~ _FORM_CONTENT_TYPE;

  my %form = map { _form_field($query, $_) } $query->param;
  return $scrubber->body(\%form);
}

# Uploads are file handles; their content is never sent
sub _form_field ($query, $name) {
  my @values = grep { !ref } _multi_param($query, $name);
  return @values ? ($name => _single_or_list(\@values)) : ();
}

# CGI warns about param() in list context since 4.08, multi_param() is newer
sub _multi_param ($query, $name) {
  return $query->can('multi_param')
    ? $query->multi_param($name)
    : $query->param($name);
}

sub _single_or_list ($values) {
  return $values->@* == 1 ? $values->[0] : $values;
}

1;

=encoding utf8

=head1 NAME

CGI::Application::Plugin::Sentry - Sentry plugin for CGI::Application

=head1 SYNOPSIS

  package My::App;
  use parent 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

  sub cgiapp_init ($self) {
    $self->param(sentry_options => {
      dsn                => 'https://key@sentry.example.com/1',
      traces_sample_rate => 0.1,
    });
  }

=head1 DESCRIPTION

Reports exceptions of run modes and records a transaction per request.

Loading the plugin (with or without import list) enables it for all
C<CGI::Application> applications of the process. It adds its callbacks to
every application object while it is created, after C<cgiapp_init>. As
callbacks of the object, they run before those of all classes, e.g. before
C<cgiapp_prerun>.

=head2 Initialization

The SDK is initialized with the application parameter C<sentry_options> (see
L<Sentry::SDK/"init">) at the first request. Persistent processes (FastCGI,
mod_perl) initialize it again only when the options change, including the
C<SENTRY_*> environment variables the SDK reads (C<SENTRY_DSN>,
C<SENTRY_RELEASE>, C<SENTRY_ENVIRONMENT>, C<SENTRY_TRACES_SAMPLE_RATE>,
C<SENTRY_MAX_BREADCRUMBS>), which FastCGI servers may set per request.

Applications without C<sentry_options> keep the SDK as another application
of the process initialized it, or initialize it from the environment
(C<SENTRY_DSN>) if none did. They never initialize it again, also not when
the environment changes.

Options are compared by value, code references aside: the callbacks C<before_send>,
C<before_send_transaction> and C<before_breadcrumb> of every request replace
those of the previous one, so closures created per request work. Other code
references in the options are not compared and keep their first value.

Callbacks need no closure over the application object, though: events
captured during a request get it in the hint as C<cgiapp>, as weak
reference. It is missing for events outside of requests and for the
transaction of a request whose application object is already gone (see
L</Errors>).

  before_send => sub ($event, $hint) {
    my $c = $hint->{cgiapp} or return $event;
    $event->{tags}{customer} = $c->param('customer');
    return $event;
  },

=head2 Requests

Every request runs in its own isolation and current scope (see
L<Sentry::SDK/"SCOPES">): C<run> is wrapped in
L<Sentry::SDK/"with_isolation_scope">, which restores the scopes of the
process however the request ends. Tags, the user, breadcrumbs etc. set
during the request stay in its scopes; breadcrumbs recorded before the
request (also in C<cgiapp_init> and C<setup>, which run when the
application object is created) are not attached to its events. Set request
specific data such as the user in C<cgiapp_prerun> or later; in a
persistent process it would be kept for all later requests otherwise. The
same holds for an application that overrides C<run>: what it does before
or after calling the inherited C<run> happens in the scopes of the process.

The transaction is named after the request method and run mode (e.g.
C<GET show>) and gets the HTTP status from C<header_props> (C<-status>,
default 200, or 302 for redirects). With C<header_type('none')> the status is
unknown and not set.

Request data contains form parameters (C<application/x-www-form-urlencoded>,
C<multipart/form-data> without uploads) and JSON bodies, filtered by
L<Sentry::DataScrubber> and limited by C<max_request_body_size>. Other
bodies are never sent. The request data is collected and scrubbed only when
an event or a sampled transaction needs it.

=head2 Sending

Events captured during C<run> are held back. When C<run> has printed the
response, STDOUT is flushed and the events are sent, so that the client
has the whole page while Sentry is waited for. The request itself still
ends only after that: under CGI when the process exits, under FastCGI or
mod_perl when the next request is accepted or the handler returns. (With
C<CGI_APP_RETURN_ONLY> or as PSGI application, the caller even outputs the
response after that.) An application calling C<exit> in C<teardown> sends
them at exit. See
L<Sentry::SDK/"SENDING">.

=head2 Errors

Exceptions of run modes are captured as unhandled (mechanism
C<auto.http.cgi_application>), whether C<error_mode> handles them or not: they are
captured before C<error_mode> runs. The transaction gets the status
C<internal_error>, unless C<error_mode> sets an HTTP status below 500 via
C<header_props>, as applications do that turn exceptions into error pages
(e.g. 404 for a "not found" exception); then the transaction gets the
status of that HTTP status like any other response.

Exceptions outside of run modes that end C<run> (e.g. in C<cgiapp_prerun>
or C<teardown>) are captured the same way, and the transaction ends with
C<internal_error>. An exception of C<error_mode> is not captured if the
exception of the run mode it handled was. Exceptions outside of C<run>
(e.g. in C<new> or C<cgiapp_init>) are not captured.

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::DataScrubber>.

=cut
