package CGI::Application::Plugin::Sentry;
use Sentry::Internal::Base;

use Scalar::Util                        qw(blessed refaddr reftype);
use Sentry::Integration::CGIApplication ();
use Sentry::Internal::Logger            qw(logger);
use Sentry::Options                     ();
use Sentry::Scope                       ();
use Sentry::SDK                         ();
use Sentry::Internal::Stacktrace        ();
use Sentry::Internal::Try               qw(try_catch);
use Sentry::Internal::Process           ();

# What init loads: preforking servers load the application in their
# manager, the plugin initializes the SDK at the first request of each
# worker. Loaded here, the workers share it.
require Sentry::Client;

Sentry::Internal::Stacktrace->register_frame_filter(__PACKAGE__,
  kind => Sentry::Internal::Stacktrace::SDK_CODE);

# At load time, as applications often load plugins without calling import
# (`use ... qw()`). The integration instruments every application of the
# process; the plugin adds the initialization from sentry_options.
sub _instrument () {
  Sentry::Integration::CGIApplication->instrument_for_plugin(
    sub ($c) { _init_once($c->param('sentry_options')) });
  return;
}
_instrument();
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_LOADED,
  'CGI::Application::Plugin::Sentry: loaded',
  \&_instrument
);

# Persistent processes (FastCGI, mod_perl) run cgiapp_init for every request.
# The environment counts, too: web servers may pass SENTRY_* variables with
# a FastCGI request. Code references are not told apart: callbacks recreated
# per request (closures over the application object) are those of the
# request, which runs in an isolation scope of its own (the integration's
# _prerun calls this in it).
{
  my $initialized_with;

  # Outside of requests (exit, cgiapp_init of the next object, an outer
  # request's root span started before _prerun), as before the client kept
  # its options: those of the latest request
  my %latest;

  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_RUNTIME,
    __PACKAGE__,
    sub {
      undef $initialized_with;
      %latest = ();
    }
  );

  sub _init_once ($options) {
    # Every application of the process gets the plugin. One without options
    # must not replace the client of another one, nor one the application
    # initialized itself, but may use SENTRY_DSN.
    return
      if !defined $options
      && (defined $initialized_with || Sentry::Scope->get_client->is_active);
    $options //= {};

    %latest = _callbacks($options);
    Sentry::Scope->get_isolation_scope->integration_data->{ +__PACKAGE__ }
      = {%latest};

    my $dump = _canonical(Sentry::Options->with_env($options));
    return if defined $initialized_with && $dump eq $initialized_with;

    # Not tried again with the same options: the request is no place to die
    # over the configuration, nor to retry it at every request
    $initialized_with = $dump;
    my $previous = Sentry::Scope->get_global_scope->client;
    try_catch(
      sub {
        Sentry::SDK->init({
          $options->%*,
          map { ($_ => _dispatcher($_, \%latest)) } keys %latest
        });
      },
      sub ($error) {
        _report_failed_init($error);
        _turn_off($previous);
      }
    );
    return;
  }
}

# A client of earlier options would go on as if configured. init may have
# replaced the previous one before it died, without closing it.
sub _turn_off ($previous) {
  my $global = Sentry::Scope->get_global_scope;
  my %open
    = map { (refaddr $_ => $_) } grep { $_ && $_->is_active } $global->client,
    $previous;
  $global->set_client(undef);
  $_->close for values %open;
  return;
}

# Once per process and error, loud also without debug
{
  my %reported;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'CGI::Application::Plugin::Sentry: failed inits reported',
    sub { %reported = () }
  );

  sub _report_failed_init ($error) {
    $error =~ s/ at \S+ line \d+\.\n\z//;
    return if $reported{$error}++;
    logger->error(__PACKAGE__
        . " could not initialize Sentry::SDK, serving requests without it: $error"
    );
    return;
  }
}

sub _callbacks ($options) {
  return
    map { ($_ => $options->{$_}) }
    grep { ref $options->{$_} eq 'CODE' } Sentry::Options->callback_names;
}

# The client keeps the callbacks of init: they hand over to those of the
# request in effect. The options compare equal only with the same
# callbacks set, so each request has every one of them.
sub _dispatcher ($name, $latest) {
  return sub {
    my $of_request
      = Sentry::Scope->get_isolation_scope->integration_data->{ +__PACKAGE__ };
    goto &{ ($of_request // $latest)->{$name} };
  };
}

# The options as a string telling them apart by value, as cheap as can be:
# compared at every request. Numbers are their string (1 and '1' are the
# same option), code references all alike, structures blessed or not by
# their class and content, a structure met again inside itself only once.
sub _canonical ($data, $seen = {}) {
  return 'u' if !defined $data;
  my $type = ref $data;
  if (!$type) {
    my $text = "$data";    # numbers of the options stay numbers
    return 's' . length($text) . ":$text";
  }
  return 'c'      if $type eq 'CODE';
  return "r$data" if $type eq 'Regexp';
  return 'seen'   if $seen->{ refaddr $data }++;

  my $class = blessed $data ? "$type=" : '';
  my $shape = reftype $data;
  return
    $class . '{'
    . join(',',
    map { _canonical($_, $seen) . _canonical($data->{$_}, $seen) }
    sort keys %$data)
    . '}'
    if $shape eq 'HASH';
  return $class . '[' . join(',', map { _canonical($_, $seen) } @$data) . ']'
    if $shape eq 'ARRAY';
  return $class . '\\' . _canonical($$data, $seen)
    if $shape eq 'SCALAR' || $shape eq 'REF';
  return $class . $shape;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

CGI::Application::Plugin::Sentry - Sentry plugin for CGI::Application

=head1 SYNOPSIS

  package My::App;
  use parent 'CGI::Application';

  use CGI::Application::Plugin::Sentry;

That is all: the DSN, release and environment come from the environment
variables C<SENTRY_DSN>, C<SENTRY_RELEASE> and C<SENTRY_ENVIRONMENT> (see
L<Sentry::SDK/"init">). Options of your own go into the application
parameter C<sentry_options>:

  sub cgiapp_init ($self) {
    $self->param(sentry_options => {
      traces_sample_rate => 0.1,
    });
  }

=head1 DESCRIPTION

Reports exceptions of run modes and records a span per request (see
L<Sentry::SDK/"TRACING">).

The work is done by L<Sentry::Integration::CGIApplication>, which
instruments every C<CGI::Application> of the process as soon as the SDK is
initialized, without the plugin. The plugin adds the initialization from
the application parameter C<sentry_options>; loading it (with or without
import list) enables the integration even before that. Loading it in
several applications instruments them once.

The integration adds its callbacks to every application object while it is
created, after C<cgiapp_init>. As callbacks of the object, they run before
those of all classes, e.g. before C<cgiapp_prerun>.

=head2 Initialization

The SDK is initialized with the application parameter C<sentry_options> (see
L<Sentry::SDK/"init">) at the first request. Persistent processes (FastCGI,
mod_perl) initialize it again only when the options change, including the
C<SENTRY_*> environment variables the SDK reads (C<SENTRY_DSN>,
C<SENTRY_RELEASE>, C<SENTRY_ENVIRONMENT>, C<SENTRY_TRACES_SAMPLE_RATE>,
C<SENTRY_MAX_BREADCRUMBS>, C<SENTRY_SEND_DEFAULT_PII>,
C<SENTRY_ENABLE_LOGS>). Under FastCGI they
are read from the environment of the process, as it was when the SDK was
loaded; variables the web server passes with a request (e.g. nginx's
C<fastcgi_param>, mod_fcgid's C<SetEnv>) take precedence. Load the SDK before the first request, e.g. with C<use>.

If C<init> dies on the options (see L<Sentry::SDK/"init">), the request
is served without Sentry: the plugin logs the error at level error, also
without C<debug>, once per process and error, and the SDK stays off,
also a client of earlier options. It is not initialized again until the
options change. Initialize the SDK at startup instead (e.g. in the
dispatch script) to have a misconfiguration stop the process.

Applications without C<sentry_options> keep the SDK as another application
of the process initialized it, or initialize it from the environment
(C<SENTRY_DSN>) if none did. They never initialize it again, also not when
the environment changes.

An application a run mode of another one runs (e.g. to embed its page) is
part of the outer one's request: its C<sentry_options> apply only if the
SDK has no client yet, and its events have the tags and the C<cgiapp> hint
of the outer application.

Options are compared by value, code references aside: the callbacks
(C<before_send>, C<before_breadcrumb>, C<traces_sampler> and the other
C<before_send_*>) of every request serve that request, so closures created
per request work. The client and its options stay as the first request
initialized them. Outside of requests, e.g. at exit, in C<cgiapp_init> or
for a root span a server integration began before C<cgiapp_prerun>, the
callbacks of the latest request run. Other code references in the options are not compared and keep
their first value.

Callbacks need no closure over the application object, though: events
captured during a request get it in the hint as C<cgiapp>, as weak
reference. It is missing for events outside of requests. Closures over
the application object, also weakened ones, work as well: the span of the
request ends as C<run> returns, while the object lives, also when a server
integration (FastCGI, mod_perl, CGI, PSGI) ends the request only later.
What C<teardown> and its callbacks call (e.g. disconnecting from a
database) is part of the span.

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

The request's span is named after the HTTP method, the application's class
and the run mode (e.g. C<GET My::Article#show>, source C<component>): the
key of the run mode in C<run_modes>, not the method or code it runs. It is
the one C<prerun_mode> chose if any, also one registered in
C<cgiapp_prerun> (as by L<CGI::Application::Plugin::AutoRunmode>); events
get the tags C<runmode> and C<cgiapp.class> (the application's class),
the span the subroutine that ran as C<code.function.name> (e.g.
C<My::Article::show>; an anonymous one as C<My::Article::runmode>). A
run mode the application lacks counts as C<AUTOLOAD>, which runs it, or as
C<E<lt>unknownE<gt>> without one, so that no value of the run mode
parameter makes names and tags of its own (Sentry groups performance data
by span name). Without AUTOLOAD, CGI::Application dies with "No
such run mode", which the server answers with 500: an error of the
request, which AUTOLOAD would answer. Under L<CGI::Application::Dispatch>,
which answers a run mode the client asked for and nothing serves with
404, as frameworks answer unknown routes, it is no error and the span
ends with 404. Whenever a run mode other than the one asked for
runs (also one C<prerun_mode> chose, e.g. a login page), the one asked for
is in the context C<cgiapp> (C<requested_run_mode>) of events, and in the
tag C<runmode.requested> if the application has it. The span gets the
HTTP status from C<header_props>
(C<-status>, default 200, or 302 for redirects). With C<header_type('none')> it gets
the status of the CGI header printed under CGI or FastCGI, none
otherwise.

Request data contains form parameters (C<application/x-www-form-urlencoded>,
C<multipart/form-data> without uploads) and JSON bodies, filtered by
L<Sentry::DataScrubber> and limited by C<max_request_body_size>. Other
bodies are never sent. The request data is collected and scrubbed only when
an event or a recorded span needs it.

=head2 Routes

Dispatched by L<CGI::Application::Dispatch> (also its C<::Regexp> and
C<::PSGI> variants), the request is named after the method and the
rule of the dispatch table that matched, source C<route>, e.g.
C<GET /:app/:rm/:id> (without the C<[post]> a rule may be restricted to;
the rules of C<::Regexp> by their pattern, without anchors and the flags
of interpolated C<qr//>). The
rule is the root span's C<http.route>.
Requests of a subclass with a C<_parse_path> of its own that doesn't call
the inherited one are named after the run mode. The SDK has to be loaded
before dispatching: initialize it in the dispatch script, or load the
applications there when only this plugin sets it up.

An application with a dispatch table of its own names the request after
the route that matched with a route resolver: a code reference given to
the integration, called with the application object as the request
begins (source C<route>, the route as C<http.route>, a regex by its
pattern like the rules of C<::Regexp>); the SDK's names
after the run mode don't replace it. Where the application starts the
request, as a CGI script without the CGI integration or a PSGI
application of its own without middleware,
L<Sentry::SDK/traces_sampler> and L<Sentry::SDK/ignore_spans> see the
route. Under a server integration (FastCGI, mod_perl, CGI, Plack, also
the middleware serving C<psgi_app>, see
L<Sentry::Integration::CGIApplication>), the
server has started the root span before the application exists:
C<traces_sampler> sees the URL (with C<psgi_app> from the second request
of a process on, the first begins before the plugin initialized the SDK),
and the route renames the span, which is
then matched against the names of C<ignore_spans> and, if one matches,
dropped with its spans (counted as C<ignored>). A resolver returning
C<undef> leaves the name to the dispatch table of
L<CGI::Application::Dispatch> or the run mode; one that dies is logged.

  sub cgiapp_init {
    my ($self) = @_;
    $self->param(sentry_options => {
      integrations => [
        Sentry::Integration::CGIApplication->new(
          route => sub { my ($app) = @_; $app->route_of($app->query->path_info) }),
      ],
    });
  }

Without resolver, it reports the route that matched with source C<route>
in C<cgiapp_prerun> or later; the request's root span has started by then,
with the name of the run mode:

  my @routes = (
    [qr{\A/articles/\d+\z} => '/articles/:id', 'article'],
    [qr{\A/search\z}       => '/search',       'search'],
  );

  sub cgiapp_prerun {
    my ($self) = @_;
    my $query = $self->query;
    for (@routes) {
      my ($pattern, $route, $run_mode) = @$_;
      next if $query->path_info !~ $pattern;
      Sentry::SDK->set_transaction_name(
        Sentry::SDK->http_transaction_name($query->request_method, $route),
        'route');
      return $self->prerun_mode($run_mode);
    }
  }

Report it there or later: before (e.g. in a C<mode_param> code ref) the
request may not have begun yet, and the name would be lost.

=head2 Front controllers: naming requests at run time

An application whose single run mode serves all pages (a front
controller) would get one name for all of its requests. Name the request
after what the run mode loaded, once it knows, with the source
C<custom>, which the SDK never replaces, also when the run mode dies
later:

  sub serve {
    my ($self)  = @_;
    my $content = My::Content->load($self->query->path_info);
    Sentry::SDK->set_transaction_name(
      Sentry::SDK->http_transaction_name(
        $self->query->request_method, ref $content));
    return $content->render;
  }

Keep the names few: the kinds of content (C<GET My::Content::Article>),
never ids, titles or paths. Errors before the name is set (e.g. while
loading the content) keep the name after the run mode.

=head2 Sending

In a FastCGI loop or under a PSGI server (also with C<psgi_app>, or
C<run_as_psgi> without L<Plack::Middleware::SentrySDK>), events are handed
to a sender process at once (see L<Sentry::SDK/"SENDING">). Under CGI, the
script's process is the request (see L<Sentry::Integration::CGI>): its
events are sent when it exits.
Elsewhere, events captured during C<run> are held back. When C<run> has
printed the response, STDOUT is flushed and the events are sent, so that
the client has the whole page while Sentry is waited for. The request
itself still ends only after that: under FastCGI or mod_perl when the next
request is accepted or the handler returns. (With C<CGI_APP_RETURN_ONLY> the caller even outputs the response
after that; as PSGI application too, unless the server has a cleanup phase
(C<psgix.cleanup>), which sends them, or it is served by
L<Plack::Middleware::SentrySDK>, which sends them once the server has
written the response.) An application calling C<exit> in C<teardown> sends
them at exit. If C<run> dies, the events are sent before the exception
leaves it (served by the middleware: once the server has answered),
within C<http_timeout> in all: whoever catches it still has to
answer (e.g. print an error page), and a persistent process would keep them
until its next request. A request to Sentry still running then is cut off
(and counted as lost in the client reports); events not yet sent go with
the next request, L<Sentry::SDK/flush> or the exit. See
L<Sentry::SDK/"SENDING">.

=head2 Errors

Exceptions of run modes are captured as unhandled (mechanism
C<auto.http.cgi_application>), with the stack of the place they were
thrown, and the request's span gets the status C<error>.

An exception C<error_mode> turns into a redirect or a client error (status
3xx or 4xx, e.g. 404 for a "not found" exception, set via C<header_type> or
C<header_props>) is how the application answers, not a failure: it is not
captured, and the span ends with the HTTP status of the response like
any other. Only server errors count as failed requests:
exceptions C<error_mode> answers with status 5xx, with an error page of
status 200 or with headers of its own (C<header_type('none')>) are
captured. Whether the request failed is decided once the response's status
is known, at the end of C<run>.

Exceptions outside of run modes that end C<run> (e.g. in C<cgiapp_prerun>
or C<teardown>) are captured the same way, and the span ends with the
status C<error>. A callback's exception (string or object) is reported as
the callback threw it, with its stack, not as CGI::Application's "Error
executing class callback in prerun stage: ..." around it, whose stack is the
same for every callback. If C<error_mode> dies, the exception of the run
mode it handled is captured instead of its own. Exceptions while the
application object is created (in C<cgiapp_init> or C<setup>) are captured
as well, once the SDK has been initialized: the plugin does that at the
first request, so only an initialization before (e.g. at process start)
covers the first object.

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::DataScrubber>.

=cut
