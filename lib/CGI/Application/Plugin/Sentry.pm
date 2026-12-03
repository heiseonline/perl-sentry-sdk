package CGI::Application::Plugin::Sentry;
use Sentry::Base;

use CGI::Application              ();
use Data::Dumper                  ();
use Scalar::Util                  qw(weaken);
use Sentry::Integration::Patcher  ();
use Sentry::Options               ();
use Sentry::Scope                 ();
use Sentry::SDK                   ();
use Sentry::Try                   qw(try_catch);
use Sentry::Web::Request          qw(guarded);
use Sentry::Web::RequestData::CGI ();

use constant {
  _HTTP_OK                    => 200,
  _HTTP_FOUND                 => 302,
  _HTTP_INTERNAL_SERVER_ERROR => 500,
};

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
  my $response = Sentry::Web::Request->in_scopes(sub ($) {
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
  my $state = delete $c->{ +__PACKAGE__ };
  $state->{request}->release if $state;
  return $response;
}

sub _add_request_callbacks ($c, @) {
  $c->add_callback(prerun   => \&_prerun);
  $c->add_callback(error    => \&_error);
  $c->add_callback(teardown => \&_teardown);
  return;
}

sub _prerun ($c, $rm) {
  guarded(sub {
    _init_once($c->param('sentry_options'));

    my $request = Sentry::Web::Request->begin(
      data   => Sentry::Web::RequestData::CGI->new(cgi => $c->query),
      name   => ($c->query->request_method // 'GET') . " $rm",
      source => 'component',
    );
    $c->{ +__PACKAGE__ } = { request => $request, error => 0 };

    my $isolation = Sentry::Scope->get_isolation_scope;
    $isolation->add_event_processor(_app_hint_processor($c));
    $isolation->set_tags({ runmode => $rm });
  });
}

# Weak references: the application holds the request, and its destruction
# ends it, also if before_send keeps the hint.
sub _app_hint_processor ($app) {
  weaken($app);
  return sub ($event, $hint) {
    weaken($hint->{cgiapp} = $app) if $app && !$hint->{cgiapp};
    return $event;
  };
}

# Runs before error_mode, which may still turn the error into a response.
# Without error_mode, run() dies right afterwards.
sub _error ($c, $error) {
  guarded(sub {
    _capture_unhandled($error);
    my $state = $c->{ +__PACKAGE__ } or return;
    $state->{error} = 1;
  });
}

# Exceptions outside of run modes (e.g. in cgiapp_prerun) reach neither the
# error nor the teardown callback. Those of run modes were captured already.
sub _end_failed_request ($c, $error) {
  my $state = delete $c->{ +__PACKAGE__ };
  guarded(sub {
    _capture_unhandled($error) if !$state || !$state->{error};
    return                     if !$state;
    $state->{request}->fail->finish;
  });
  return;
}

sub _capture_unhandled ($error) {
  Sentry::Scope->get_current_scope->capture_exception($error,
    { mechanism => { type => 'auto.http.cgi_application', handled => 0 } });
  return;
}

# An error_mode that answers with a status of its own below 500 (e.g. 404 for
# a "not found" exception) handled the error; otherwise the request failed
sub _teardown ($c) {
  my $state = $c->{ +__PACKAGE__ } or return;
  guarded(sub {
    my ($http_status, $set_by_application) = _http_status($c);
    $state->{request}->fail
      if $state->{error}
      && !($set_by_application && $http_status < _HTTP_INTERNAL_SERVER_ERROR);
    $state->{request}->finish($http_status);
  });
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
C<GET show>, source C<component>) and gets the HTTP status from C<header_props> (C<-status>,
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
