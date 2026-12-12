package Sentry::SDK;
use Sentry::Internal::Base;

use Carp ();

use version 0.77                             ();
use Sentry::Internal::AtExit                 ();
use Sentry::Internal::CheckIn                ();
use Sentry::Internal::CheckIn::MonitorConfig ();
use Sentry::Internal::Client::Cores          ();
use Sentry::Internal::Client::Integrations   ();
use Sentry::Internal::Clock                  ();
use Sentry::Env                              ();
use Sentry::FeatureFlags                     ();
use Sentry::LogEntry                         ();
use Sentry::Internal::Logger                 ();
use Sentry::Internal::Process                ();
use Sentry::Logs                             ();
use Sentry::Metrics                          ();
use Sentry::Options                          ();
use Sentry::Internal::Runtime                ();
use Sentry::Internal::Guard                  ();
use Sentry::Internal::Id::CheckIn            ();
use Sentry::Internal::Init                   ();
use Sentry::Scope                            ();
use Sentry::Internal::Tracing::Baggage       ();
use Sentry::Internal::Try                    ();
use Sentry::Uwe                              ();
use Sentry::Instrumentation                  ();
use Sentry::Instrumentation::Web::Request    ();

our $VERSION = version->declare('2.1.4');

# Applications mock these class methods in their tests; code of the SDK
# therefore uses Sentry::Scope, never Sentry::SDK.

sub init ($package, $given_options = {}) {
  $given_options //= {};

  # Before the options are read: reading them has things to tell, too. An
  # invalid value dies below.
  Sentry::Internal::Logger::logger()
    ->set_debug(Sentry::Env::flag($given_options->{debug}));

  my $options = Sentry::Options->for_init({
    $given_options->%*,
    _metadata => {
      ($given_options->{_metadata} // {})->%*,
      sdk => {
        name     => 'sentry.perl',
        packages => [{ name => 'cpan:Sentry-SDK', version => "$VERSION" }],
        version  => "$VERSION",
      },
    },
  });

  my $client = ($options->dsn || $options->transport)
    && !_held_back($options) ? _new_client($options) : undef;
  my $core     = $client && Sentry::Internal::Client::Cores->of($client);
  my $global   = Sentry::Scope->get_global_scope;
  my $previous = $global->client;
  $global->set_client($client);

  # What waits for a client, e.g. a request a server integration began
  # without (CGI::Application::Plugin::Sentry initializes in it). Before
  # SENTRY_TRACE, as when the request began with a client: SENTRY_TRACE
  # then replaces the trace of its scope, not of its span.
  Sentry::Internal::Init->client_made($client) if $client;

  # A process started by a traced one, e.g. a job runner, continues its
  # trace (https://develop.sentry.dev/sdk/foundations/trace-propagation/).
  # Before the integrations: one may enter the scopes of a request.
  my $trace = Sentry::Env::get('SENTRY_TRACE');
  Sentry::Scope->get_isolation_scope->continue_trace({
    'sentry-trace' => $trace,
    baggage        => Sentry::Env::get('SENTRY_BAGGAGE')
  })
    if defined $trace;

  $core->setup_integrations      if $client;
  Sentry::Uwe->join_in($options) if $client;

  # The session of the program. A program serving requests has none, also
  # if found out only later (see capture_session of the core); one
  # initialized during a request (e.g. under mod_perl) would replace the
  # session of the request.
  if ( $client
    && $options->auto_session_tracking
    && !Sentry::Internal::Runtime->is_web_application) {
    $core->continue_application_session(Sentry::Scope->get_isolation_scope,
      Sentry::Internal::Client::Cores->of($previous));
  }

  # An empty DSN turns the SDK off on purpose
  _report_missing_dsn($options)
    if !$client && !defined $options->dsn && !$options->transport;

  # Events still queued in the previous client would be lost otherwise
  $previous->close;
  return;
}

# A client whose transport cannot be created would lose every event: the
# SDK stays off instead, as without DSN. Once per transport class:
# CGI::Application applications initialize per request, and errors may
# differ in details like addresses.
{
  my %warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::SDK: transports warned about',
    sub { %warned = () }
  );

  sub _new_client ($options) {
    # Outside: a broken installation dies, as loading the SDK did
    require Sentry::Client;
    return Sentry::Internal::Try::try_catch(
      sub { Sentry::Client->new(options => $options) },
      sub ($error) {
        my $transport = $options->transport;
        chomp(my $message = "Sentry::SDK sends nothing: $error");
        Sentry::Internal::Logger::logger()->warn($message)
          if !$warned{ ref $transport || $transport // '' }++;
        return undef;
      }
    );
  }
}

# Tests must not fill a project with their errors because the environment
# they run in has a DSN (a developer's shell, CI). A transport of their
# own (Sentry::Test's) and a Sentry on the test's host
# (Sentry::Test::Server) are what tests send to: those are left alone.
# Held back, the SDK is disabled as without DSN
# (https://develop.sentry.dev/sdk/foundations/client/#concepts).
{
  my $logged;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::SDK: tests running logged',
    sub { undef $logged }
  );

  sub _held_back ($options) {
    return !!0
      if $options->transport
      || !$options->is_test_run
      || $options->parsed_dsn->is_on_loopback;
    my $logger = Sentry::Internal::Logger::logger();
    if (!$logged && $logger->is_logging) {
      $logged = 1;
      $logger->log('Sentry::SDK sends nothing: tests run (HARNESS_ACTIVE)'
          . ' and the DSN is not on this host; send_in_tests sends all the same'
      );
    }
    return !!1;
  }
}

use constant _NO_DSN => 'Sentry::SDK sends nothing: it has no DSN';

# Without a DSN outside of web requests is common (development, tests,
# commands); in a CGI or FastCGI request, or where an integration knows why
# it is missing, the DSN was meant to be there. Once per process:
# CGI::Application applications initialize per request, and children forked
# after an init in a startup file inherit the flag.
{
  my $warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::SDK: missing DSN warned about',
    sub { undef $warned }
  );

  sub _report_missing_dsn ($options) {
    my $hint = Sentry::Internal::Client::Integrations->from_options($options)
      ->missing_dsn_hint;
    my $message
      = _NO_DSN
      . (
        defined $hint
        ? ". $hint"
        : ' (option dsn or environment variable SENTRY_DSN)');
    return Sentry::Internal::Logger::logger()->log($message)
      if !defined $hint && !exists $ENV{GATEWAY_INTERFACE};
    Sentry::Internal::Logger::logger()->warn($message) if !$warned++;
    return;
  }
}

sub get_client ($package) {
  return Sentry::Scope->get_client;
}

sub get_global_scope ($package) {
  return Sentry::Scope->get_global_scope;
}

sub get_isolation_scope ($package) {
  return Sentry::Scope->get_isolation_scope;
}

sub get_current_scope ($package) {
  return Sentry::Scope->get_current_scope;
}

sub with_scope ($package, $cb) {
  return Sentry::Scope->with_scope($cb);
}

sub with_isolation_scope ($package, $cb) {
  return Sentry::Scope->with_isolation_scope($cb);
}

sub _capture_context ($capture_context) {
  return { capture_context => ref $capture_context ? $capture_context : undef };
}

# Each argument is told by its type: a list after the message is the
# parameters of a template (as for Sentry::SDK->logger), text the level, a
# hash the capture context
sub capture_message ($package, $message, @arguments) {
  my $parameters = ref $arguments[0] eq 'ARRAY'     ? shift @arguments : undef;
  my $level      = @arguments && !ref $arguments[0] ? shift @arguments : undef;
  my ($capture_context, @ignored) = @arguments;
  Sentry::Internal::Logger::logger()
    ->warn('capture_message: ignoring arguments after the capture context')
    if @ignored;

  return Sentry::Scope->get_current_scope->capture_message(
    $parameters && $parameters->@*
    ? Sentry::LogEntry->new(template => $message, parameters => $parameters)
    : $message,
    $level, _capture_context($capture_context)
  );
}

sub capture_event ($package, $event, $capture_context = undef) {
  return Sentry::Scope->get_current_scope->capture_event($event,
    _capture_context($capture_context));
}

sub capture_exception ($package, $exception, $capture_context = undef) {
  return Sentry::Scope->get_current_scope->capture_exception($exception,
    _capture_context($capture_context));
}

# Not the last event: feedback refers to one
sub capture_feedback ($package, $feedback, $hint = undef) {
  return Sentry::Scope->get_current_scope->capture_feedback($feedback, $hint);
}

# The SDK's own diagnostics are Sentry::Internal::Logger::logger
sub logger ($package) {
  state $logger = Sentry::Logs->new;
  return $logger;
}

sub metrics ($package) {
  state $metrics = Sentry::Metrics->new;
  return $metrics;
}

sub last_event_id ($package) {
  return Sentry::Scope->get_isolation_scope->last_event_id;
}

# The isolation scope: what applications configure belongs to the whole
# request (or job), not only to the innermost with_scope block. Not while
# the SDK is disabled, as the spec says.
sub configure_scope ($package, $cb) {
  $cb->(Sentry::Scope->get_isolation_scope)
    if Sentry::Scope->get_client->is_active;
  return;
}

sub add_breadcrumb ($package, $crumb, $hint = undef) {
  Sentry::Scope->get_isolation_scope->add_breadcrumb($crumb, $hint);
  return;
}

# Errors of the whole request get the flags, the active span those
# evaluated in it
# Spec: foundations/client/integrations/feature-flags/#tracking-feature-flag-evaluations
sub add_feature_flag ($package, $flag, $result) {
  $result = Sentry::FeatureFlags->checked($flag, $result) // return;
  Sentry::Scope->get_isolation_scope->add_feature_flag($flag, $result);
  my $span = Sentry::Scope->get_active_span;
  $span->set_flag($flag, $result) if $span;
  return;
}

sub _configure_isolation_scope ($method, @args) {
  Sentry::Scope->get_isolation_scope->$method(@args);
  return;
}

sub set_tag ($package, $key, $value) {
  _configure_isolation_scope(set_tag => $key, $value);
}

sub set_tags ($package, $tags) {
  _configure_isolation_scope(set_tags => $tags);
}

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#public-api
sub set_attributes ($package, $attributes) {
  _configure_isolation_scope(set_attributes => $attributes);
}

sub set_extra ($package, $name, $value) {
  _configure_isolation_scope(set_extra => $name, $value);
}

sub set_extras ($package, $extras) {
  _configure_isolation_scope(set_extras => $extras);
}

sub set_context ($package, $name, $context) {
  _configure_isolation_scope(set_context => $name, $context);
}

sub set_user ($package, $user) {
  _configure_isolation_scope(set_user => $user);
}

sub set_level ($package, $level) {
  _configure_isolation_scope(set_level => $level);
}

sub set_transaction_name ($package, $name, $source = undef) {
  _configure_isolation_scope(set_transaction_name => $name, $source);
}

sub http_transaction_name ($package, $method, $target) {
  return Sentry::Instrumentation::Web::Request::http_transaction_name($method,
    $target);
}

sub get_current_span ($package) {
  return Sentry::Scope->get_active_span;
}

sub ignore_current_request ($package) {
  my $span = Sentry::Scope->get_active_span or return;
  $span->root_span->ignore;
  return;
}

# https://develop.sentry.dev/sdk/telemetry/spans/#starting-spans: name,
# attributes, parent_span (undef for a root span), active, links. With
# $code, the span ends when it returns, with status error if it dies.
sub start_span ($package, $options, $code = undef) {
  Carp::croak('start_span takes a code reference as block')
    if defined $code && ref $code ne 'CODE';
  my $span = Sentry::Scope->get_current_scope->start_span($options);
  return $code ? Sentry::Instrumentation::run_in_span($span, $code) : $span;
}

sub continue_trace ($package, $headers, $cb) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {

    # A span of the enclosing code would take precedence over the trace
    $_->set_span(undef)->set_transaction_name(undef)
      for $scope, Sentry::Scope->get_current_scope;
    $scope->continue_trace($headers);
    return $cb->($scope);
  });
}

# Like continue_trace, with a trace of its own
sub new_trace ($package, $cb) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $_->set_span(undef)->set_transaction_name(undef)
      for $scope, Sentry::Scope->get_current_scope;
    $scope->set_new_propagation_context;
    return $cb->($scope);
  });
}

sub get_traceparent ($package) {
  return undef if !Sentry::Scope->get_client->is_active;
  my ($trace_parent) = Sentry::Scope->trace_propagation;
  return $trace_parent;
}

sub get_baggage ($package) {
  return undef if !Sentry::Scope->get_client->is_active;
  my (undef, $sampling_context) = Sentry::Scope->trace_propagation;
  return Sentry::Internal::Tracing::Baggage::with_sentry_entries(undef,
    $sampling_context);
}

# Returns the id of the check-in, or undef if it was not sent. Invalid
# arguments are reported, not thrown: the job with a typo in its monitor
# configuration must still run.
# Spec: telemetry/check-ins/#capture-check-in
sub capture_check_in ($package, $check_in, $monitor_config = undef) {
  return _invalid_check_in('capture_check_in takes a hash reference')
    if ref $check_in ne 'HASH';
  return _invalid_check_in('trace_id is set by the SDK')
    if exists $check_in->{trace_id};
  return _invalid_check_in('monitor_config is given twice')
    if exists $check_in->{monitor_config} && defined $monitor_config;
  return _capture_check_in($check_in->%*,
    defined $monitor_config ? (monitor_config => $monitor_config) : ());
}

sub _invalid_check_in ($reason) {
  _warn_check_in("Not sending the check-in: $reason");
  return undef;
}

# Naming the caller of Sentry::SDK
sub _warn_check_in ($warning) {
  chomp(my $message = Carp::shortmess($warning =~ s/\n\z//r));
  Sentry::Internal::Logger::logger()->warn($message);
  return;
}

# A mistake in the monitor configuration costs only the mistaken part:
# without the check-in, Sentry would report the job as missed
sub _capture_check_in (%arguments) {
  my @problems;
  if (defined(my $given = $arguments{monitor_config})) {
    ($arguments{monitor_config}, @problems)
      = Sentry::Internal::CheckIn::MonitorConfig->parse($given);
  }

  # Outside of try_catch, which Carp skips, so would not name the caller
  my $invalid;
  my $check_in = Sentry::Internal::Try::try_catch(
    sub {
      Sentry::Internal::CheckIn->new(%arguments,
        trace_id => Sentry::Scope->trace_id);
    },
    sub ($error) { $invalid = $error; undef }
  );
  return _invalid_check_in($invalid) if defined $invalid;
  _warn_check_in($_) for @problems;
  return Sentry::Internal::Try::try_catch(
    sub {
      my (undef, $dynamic_sampling_context)
        = Sentry::Scope->trace_propagation;
      Sentry::Scope->get_client->capture_check_in($check_in,
        $dynamic_sampling_context);
    },
    sub ($error) {
      Sentry::Internal::Logger::logger()
        ->error("Capturing the check-in failed: $error");
      return undef;
    }
  );
}

# Runs $cb between check-ins in_progress and ok, or error if it dies or
# exits with an error status. Returns what
# $cb returns; what it dies with passes. Invalid arguments only cost the
# check-ins.
# Microseconds are more than Sentry shows; finer digits are floating point
# noise (0.30000000000000004)
sub _microseconds ($seconds) {
  return 0+ sprintf '%.6f', $seconds;
}

sub monitor ($package, $monitor_slug, $cb, $monitor_config = undef) {
  Carp::croak('monitor needs a code reference') if ref $cb ne 'CODE';
  my %check_in = (
    monitor_slug => $monitor_slug,
    check_in_id  => Sentry::Internal::Id::CheckIn->generate->to_string
  );
  my $id = _capture_check_in(
    %check_in,
    status => Sentry::Internal::CheckIn::IN_PROGRESS,
    defined $monitor_config ? (monitor_config => $monitor_config) : (),
  );

  my $started = Sentry::Internal::Clock::monotonic();
  my $ended   = sub ($status) {
    _capture_check_in(
      %check_in,
      status   => $status,
      duration =>
        _microseconds(Sentry::Internal::Clock::monotonic() - $started),
    ) if defined $id;
  };
  return Sentry::Internal::Guard->call(
    $cb,
    sub ($failed, $) {
      $ended->($failed
        ? Sentry::Internal::CheckIn::ERROR
        : Sentry::Internal::CheckIn::OK);
    },
    sub (@) { $ended->(Sentry::Internal::CheckIn::OK) },
  );
}

# The session of the program, see "RELEASE HEALTH". A web application has
# none: it would replace the session of the request.
sub start_session ($package) {
  return Sentry::Internal::Logger::logger()
    ->log('A web application has no session of its own')
    if Sentry::Internal::Runtime->is_web_application;
  Sentry::Internal::Client::Cores->current->start_session(
    Sentry::Scope->get_isolation_scope);
  return;
}

sub end_session ($package) {
  Sentry::Internal::Client::Cores->current->end_application_session;
  return;
}

sub flush ($package, $timeout = undef) {
  return Sentry::Scope->get_client->flush($timeout);
}

sub close ($package, $timeout = undef) {
  return Sentry::Scope->get_client->close($timeout);
}

# What is still pending is sent within shutdown_timeout when the process
# exits normally, also when a prefork worker is stopped gracefully
# Spec: foundations/transport/#background-sending
Sentry::Internal::AtExit->register(
  Sentry::Internal::AtExit::END_SESSIONS,
  'Sentry::SDK session',
  sub {
    Sentry::Internal::Client::Cores->of(
      Sentry::Scope->get_global_scope->client)->end_application_session;
  }
);
Sentry::Internal::AtExit->register(
  Sentry::Internal::AtExit::FLUSH,
  'Sentry::SDK flush',
  sub {
    my $client = Sentry::Scope->get_global_scope->client;
    Sentry::Internal::Logger::logger()
      ->warn('Not all events were sent before exit')
      if !$client->flush;
  }
);

# Where the SDK's END block was before: perl runs it before the END blocks
# of the modules loaded above (e.g. Cpanel::JSON::XS), which sending needs.
# Exits that skip END blocks (POSIX::_exit, exec, kill -9) skip the steps.
END {
  Sentry::Internal::AtExit->run;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

__END__

=encoding utf-8

=head1 NAME

Sentry::SDK - sentry.io integration

=head1 SYNOPSIS

  use Sentry::SDK;

  Sentry::SDK->init({
    dsn => "https://examplePublicKey@o0.ingest.sentry.io/0",

    # Adjust this value in production
    traces_sample_rate => 1.0,
  });

=head1 DESCRIPTION

Captures errors and messages and records performance data (spans)
and sends them to L<Sentry|https://sentry.io>, following
L<Sentry's SDK specification|https://develop.sentry.dev/sdk/>.

This is the reference of the API and the options. L<Sentry::SDK::Manual>
shows how to set the SDK up for each kind of application (scripts, CGI,
FastCGI, mod_perl, PSGI, Mojolicious) and how to use it. Upgrading from
1.x: see the migration guide,
L<MIGRATION.md|https://github.com/heiseonline/perl-sentry-sdk/blob/master/MIGRATION.md>.

=head1 WITHOUT CLIENT

Before L</init>, after an C<init> without DSN and after L</close>, every
function of this module, of L<Sentry::Scope>, L</logger> and L</metrics>
works without dying or warning and sends nothing. Scope data (tags, user,
...) is kept as usual, but breadcrumbs are not recorded and the callback of
L</configure_scope> is not called, as the
L<spec|https://develop.sentry.dev/sdk/foundations/client/> says for a
disabled SDK. Functions returning objects or names
(the scopes, L</logger>, L</metrics>, L</http_transaction_name>) return
them as with a client; the others return:

=over

=item *

C<undef>: the C<capture_*> functions, L</capture_check_in>,
L</last_event_id>, L<get_traceparent|/"get_traceparent, get_baggage">,
L<get_baggage|/"get_traceparent, get_baggage">, and
L</get_current_span> outside of a span (in a request served by a web
integration: the request's L<Sentry::Tracing::NoopSpan>)

=item *

a L<Sentry::Tracing::NoopSpan>, which records and sends nothing when it
ends: L</start_span>

=item *

true: L</flush>, L</close> (nothing is pending)

=item *

what the callback returns: L</with_scope>, L</with_isolation_scope>,
L</continue_trace>, L</new_trace>, L</monitor> (which sends no check-ins)

=item *

nothing: the functions setting data, L</add_breadcrumb>,
L<start_session|/"start_session, end_session">,
L<end_session|/"start_session, end_session">, the methods of L</logger> and
L</metrics>

=back

L</get_client> returns a client that is not active: a
L<Sentry::Client::NoOp>, or the closed client.

=head1 SCOPES

Data attached to events (tags, the user, contexts, extra data,
breadcrumbs, feature flags, the active span) lives in scopes. As
L<Sentry's scope model|https://develop.sentry.dev/sdk/foundations/state-management/scopes/>
describes, this SDK has three of them in effect at any time:

=over

=item global scope

One per process. Data that applies to every event; the client lives here.

=item isolation scope

One per unit of work: a request (the framework plugins clone one for every
request) or a job (L</with_isolation_scope>). L</"set_tag, set_tags">, L</set_user>,
L</add_breadcrumb>, L</add_feature_flag>, L</configure_scope> etc. write here.
It also holds the id of the last event (L</last_event_id>) and the trace
that errors outside of spans are linked by.

=item current scope

One per block of code (L</with_scope>) and per active span: starting a
span forks it (see
L<current scope|https://develop.sentry.dev/sdk/foundations/state-management/scopes/#current-scope>),
the fork holds the span and is in effect until the span ends. What is set
on the current scope meanwhile (L<get_current_scope|/"get_global_scope, get_isolation_scope, get_current_scope">)
belongs to the
span and its events and ends with it.

=back

An event gets the data of all three, in the order global, isolation,
current: data of a later scope wins, and data given to the capture call
wins over all of them. Breadcrumbs of all three are combined in the order
they were added; feature flags of a later scope count as evaluated after
those of an earlier one.

Switching scopes uses Perl's C<local>: a block (L</with_scope>,
L</with_isolation_scope>) restores the previous scopes however it is
left, also by an exception.

Callbacks of non-blocking code run after the block that registered them has
been left. Callbacks of L<Mojo::Promise>, L<Mojo::IOLoop> timers and
non-blocking L<Mojo::UserAgent> requests take the scopes along (see
L<Sentry::Integration::MojoIOLoop>), as do those of L<AnyEvent> (see
L<Sentry::Integration::AnyEvent>), L<AnyEvent::HTTP> requests, L<Future>s
and C<await> of L<Future::AsyncAwait> (see L<Sentry::Integration::Future>)
and L<IO::Async> (see L<Sentry::Integration::IOAsync>); for others use
L<Sentry::Scope/"bind_scopes">. Threads of L<Coro> start with clones of
the scopes they were created in and keep them to themselves, whichever
thread runs when (see L<Sentry::Integration::Coro>). The isolation and
current scope in effect are a L<Sentry::Scope::Context>, which code that
runs later, but in no block of its own, can take along and put in effect.

=head1 TRACING

With L</traces_sample_rate> or L</traces_sampler> set, the SDK records
spans and sends them as
L<spans|https://develop.sentry.dev/sdk/telemetry/spans/> (version 2,
streamed): there are no transactions. A unit of
work (a request, a job, a script) is a root span, a span without parent;
the framework integrations start one per request and child spans for
outgoing HTTP requests, database queries, templates etc. L</start_span>
starts spans of the application's own code. Sentry needs to be 26.8 or
newer (also self-hosted): older versions drop these spans without a word.

Sampling is decided once per root span, when it starts (see
L</traces_sample_rate>, L</traces_sampler>); its children follow. Spans
that are not sampled, or ignored (see L</ignore_spans>), are
L<Sentry::Tracing::NoopSpan>s: they record nothing, but pass the trace on.
Children of an ignored span become children of its parent.

A span is sent once it has ended, after L</before_send_span>. Ended spans
wait in a buffer per trace, which is sent once the root span of the trace
has ended (e.g. as a request ends), once it holds 1000 spans or about
1 MB, and all of it once its oldest span has waited
L</batch_flush_interval> (5 seconds by default). Perl has no flusher
thread: the interval is checked whenever a span ends and where
integrations wait for work, and
L</flush> and L</close> (also at exit) send what is left. An envelope carries spans of one trace only, with
its dynamic sampling context frozen when they are sent, and at most 1000
spans and about 1 MB: Relay rejects all spans of an envelope beyond its
size limit, 1 MiB for a span item by the
L<spec|https://develop.sentry.dev/sdk/foundations/envelopes/#size-limits>.
A span of about 1 MB or more is cut to fit: the largest strings of its
attributes to the same length, then its largest lists are left out (its
name and links are not cut).
Strings of attributes (also of logs and metrics) are cut after 100,000
characters anyway, not after L</max_value_length>.

Without transactions, L</before_send> no longer sees the traces of
requests; what it dropped by URL, header or tag is decided elsewhere.
The root span of a request starts with what describes the request,
scrubbed: C<http.request.method>, C<url.full>, C<url.path>,
C<url.scheme>, C<url.query>, C<user_agent.original> and a few headers as
C<< http.request.header.<name> >> (see
L<attributes at span start|https://develop.sentry.dev/sdk/telemetry/spans/#attributes-at-span-start>).
L</ignore_spans> drops spans by name and these attributes;
L</traces_sampler> gets them, too, and the request unscrubbed with all its
headers, and can return 0. Requests of method C<OPTIONS> get no root span
(see L</trace_options_requests>), health checks are ignored (see
L</trace_health_checks>), and L</trace_ignore_status_codes> drops
those answered with a status of no interest. A decision taken
later, e.g. once the run mode of a request is known, ignores the request's
spans with L</ignore_current_request>.

  Sentry::SDK->init({
    traces_sample_rate => 0.2,
    ignore_spans       => [{ attributes => { 'url.path' => qr{/health\z} } }],
    traces_sampler     => sub ($context) {
      my $agent = $context->{'http.request.header.user-agent'} // [];
      return 0 if grep {/\bmonitoring\b/} @$agent;
      return $context->{default_sample_rate};
    },
  });

  sub cgiapp_prerun ($self, $run_mode) {
    Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
  }

A span is sent only by the process that started it: spans a forked child
starts under a span of its parent are sent by the child, as children of
that span, while the copies of the parent's spans ending in the child
(e.g. at its exit) are not sent twice.

  my $span = Sentry::SDK->start_span({ name => 'resize images' });
  ...;
  $span->end;

=head1 DISTRIBUTED TRACING

A service called by another one continues its trace, so that Sentry shows
one trace across both: the caller's C<http.client> span is the parent of the
callee's root span, and the callee follows the caller's sampling decision.
This works without configuration between services using this SDK or
another Sentry SDK (see
L<trace propagation|https://develop.sentry.dev/sdk/foundations/trace-propagation/>):

=over

=item outgoing requests

L<HTTP::Tiny>, L<LWP::UserAgent>, L<Mojo::UserAgent> and L<AnyEvent::HTTP>
requests carry the C<sentry-trace> and C<baggage> headers (see
L</trace_propagation_targets>), and the W3C C<traceparent> header with
L</propagate_traceparent>. Entries of other vendors in a C<baggage>
header the application sets are kept.

=item incoming requests

The framework and server integrations (Mojolicious, Plack, CGI::Application,
mod_perl, FastCGI) continue the trace of the C<sentry-trace> and C<baggage>
headers of a request. Malformed headers are ignored: the request starts a
trace of its own.

=item processes

A process started with the environment variables C<SENTRY_TRACE> and
C<SENTRY_BAGGAGE> (the values of the headers) continues their trace from
L</init> on, e.g. a job run by a traced service. Commands run with
backticks, L<IPC::Open2>, L<IPC::Open3> or L<IPC::Cmd> get them from
L<Sentry::Integration::Subprocess>.

=item other units of work

Messages of a job queue and the like continue a trace with
L</continue_trace>; L</"get_traceparent, get_baggage"> give the
values to pass on, e.g. in HTML meta tags for a browser SDK.

=back

The incoming sampling decision applies even if L</traces_sample_rate> is
0; without one, the service decides with its own rate. A public service
whose callers are not trusted can decide with its own rate anyway (see
L</trust_incoming_sampling>). All services of a
trace decide with the same random number, so services with the same rate
keep or drop a trace together. With tracing disabled (no
L</traces_sample_rate>), a service still passes the trace on, and its
errors are linked to it; outside of spans, it leaves the decision to the
services it calls. With a L</traces_sample_rate> of 0, it passes on a
negative decision there as well
(L<spec|https://develop.sentry.dev/sdk/foundations/trace-propagation/#spec-default-propagation>).

The L<dynamic sampling context|https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/>
(release, environment, name of the root span, sample rate etc. of the
service that started the trace) is passed on in the C<baggage> header
unchanged and sent with every event of the trace, so that Sentry samples
whole traces. Names made from URLs (source C<url>) are left out of it, as
they may contain ids.

Traces of other Sentry organizations are not continued (see L</org_id>).

=head1 SENDING

Where an application serves many requests in one process, a sender process
sends its events in the background, as the L<transport
spec|https://develop.sentry.dev/sdk/foundations/transport/#background-sending>
asks: the SDK hands each envelope to it through a socket and returns at
once, so neither the response nor the worker waits for Sentry. That is the
case under L<Plack::Middleware::SentrySDK> (unless the server runs the
application once, as L<Plack::Handler::CGI> does), also with the
Mojolicious plugin or L<CGI::Application> served by a PSGI server, and with
a FastCGI loop (L<Sentry::Integration::FCGI>); each of them tells the SDK
when it starts serving a request. Under mod_perl
(L<Sentry::Integration::ModPerl>) events are sent in the cleanup phase
after the response instead, unless L</background_sender> is 1: a sender per
worker costs memory (see below), and an Apache runs many workers. The
daemons of Mojolicious send in the background of their event loop anyway.

Each process gets its own sender on its first event, also each worker a
preforking server forks; a worker never uses the sender of its parent. The
sender is a new perl process (started with the perl, the C<@INC> and the
taint mode of the worker) rather than a copy of the worker: it loads only
the transport and L<HTTP::Tiny>, L<IO::Socket::SSL> only for an https DSN,
not the worker's memory. Measured with an https DSN, that is about 25 MB
resident per worker, about 17 MB of it the sender's own memory and the rest
shared libraries, whose pages all senders share; an http DSN costs less,
without TLS. One sender shared by all workers of a server
would cost less, but is not implemented. It closes the files of the
worker, ignores the signals a server sends its process group, and ends
once its worker has ended and it has sent what it got, within
L</shutdown_timeout>; a child the worker forked without C<exec> keeps it
until that child ends or sends an event itself. It is started detached,
so it is no child of the worker: the application's C<wait> never sees it,
and it leaves no zombie, also with C<$SIG{CHLD}> ignored. C<ps> shows it
as S<C<sentry sender of>> the worker's pid.

Relative directories in C<@INC> (C<perl -Ilib>) are taken as of the
working directory when the SDK was loaded, so a worker changing its
directory later starts its sender with the same modules. The sender
inherits the worker's environment, but for the variables describing a
request (CGI and FastCGI headers, C<HTTP_PROXY> among them), the proxy
variables (the proxy is part of the configuration, see L</http_proxy,
https_proxy>) and C<PERL5OPT>, whose modules (e.g.
L<Sentry::SDK::Auto>) are the worker's. The rest is kept on purpose:
TLS and resolver settings (C<SSL_CERT_FILE>, C<OPENSSL_CONF>,
C<RES_OPTIONS> ...) may be needed to reach Sentry, which an allowlist
would miss. Under taint mode it runs with C<PATH> set to F</usr/bin:/bin>
and without C<IFS>, C<CDPATH>, C<ENV> and C<BASH_ENV>.

The sender sends one envelope after the other, keeping the connection to
Sentry open, and applies the rate limits, the suspension after network
errors and the client reports itself, as the worker does without it. At
most L</transport_queue_size> envelopes wait for it; further ones are
dropped (C<queue_overflow>). If it ends unexpectedly, the envelopes it got
are lost (C<internal_sdk_error>), those it did not get yet are sent by the
worker itself, as are the following ones until another sender starts with
the next event, at most every 30 seconds. When Sentry is slow (e.g. at
exit), events are sent before spans. If it cannot start at all
(e.g. no C<fork>, or the new perl cannot load the SDK), the process sends
without it, as described next. L</background_sender> turns it off.

As it ignores C<TERM>, a service manager that signals the whole process
group or cgroup (systemd's default C<KillMode=control-group>) cannot stop
it early: it ends on its own once its worker is gone, at most
L</shutdown_timeout> seconds later, dropping what it has not sent by then
with a warning. With a slow or unreachable Sentry, a restart of the
service may take that much longer.

Everywhere else, i.e. in scripts, under CGI and on Windows, starting a
process would cost more than it saves: events are sent with L<HTTP::Tiny>,
and the application waits for the response, at most L</http_timeout>
seconds. Inside a running L<Mojo::IOLoop> of an application using
Mojolicious (its daemons, also preforking ones), they are sent in the
background of the loop with L<Mojo::UserAgent> instead, at most 30 at a
time; further ones are dropped.

Without sender process, events of a request (of a CGI script, or served
by L<CGI::Application::Plugin::Sentry> or L<Plack::Middleware::SentrySDK>)
are held back and sent when the response is complete, at most
L</transport_queue_size> of them. No request is started after
L</http_timeout> seconds, so a request started just before may take up
to twice that; the rest follows with the next request. If the request
dies, they are sent before the exception leaves the SDK, so that a
persistent process does not keep them until its next request; the error
page waits for that at most L</http_timeout> seconds in all. Pending
events are sent at a normal exit of the process (also of a prefork worker
stopped gracefully), within L</shutdown_timeout>; with a sender process,
the exit waits until it has sent them. C<QUIT>, which stops the processes
of Mojolicious' C<prefork> and C<hypnotoad> gracefully, is ignored
meanwhile. Exits that skip C<END> blocks (C<POSIX::_exit>, C<exec>,
C<kill -9>) lose what was not handed over yet.
A forked child never sends events of its parent.

A request that fails without response for a reason that may be gone a
moment later (a refused, reset or unreachable connection, one closed
without response, e.g. a kept connection Sentry closed meanwhile) is sent
again, as the
L<spec|https://develop.sentry.dev/sdk/foundations/client-reports/#how-to-handle-failed-requests>
allows for network errors. In the background, where no application waits
(a sender process, or a L<Mojo::IOLoop> on a timer of the loop), the
pauses double from about 0.2 seconds (0.2, 0.4, 0.8, ...) as long as the
attempts end within 30 seconds of the first one, so that an envelope
outlives a restart of Sentry or its proxy. Meanwhile the envelope still
counts as pending: the sender process sends the envelopes behind it
afterwards, in a L<Mojo::IOLoop> it is one of the 30 requests at most.
Where the application waits for the request, it is sent again once only,
after about 0.2 seconds, and all attempts together stay within
L</http_timeout> from the first one, so that an outage costs a CGI script,
which no suspension outlives, little with every event: waiting for a
request takes no longer than without retries, though a refused connection
now costs about 0.2 seconds instead of none, and a timeout uses up that
time. The pauses vary by up to a quarter, so that the workers of a server
do not come back at once. L</flush> waits for them at most its timeout,
while they go on; at exit L</shutdown_timeout> ends them, also those of a
sender process whose worker ended, and of a Mojolicious worker leaving its
loop. A retry starts only with a quarter of a second left, and not once
other requests found Sentry unreachable (see the suspension below) or
rate limiting what the envelope holds. During a longer outage, envelopes
pile up behind the ones retried: they wait in the queue of the sender
process or are dropped once 30 are pending in a L<Mojo::IOLoop>
(C<queue_overflow>), until the retries give up and sending is suspended. Only when the
last attempt failed is the envelope lost (C<network_error>), and only then
does it count for the suspension below. Not retried are failed name
resolution, which no timeout bounds, TLS failures (e.g. an untrusted
certificate), and whatever Sentry answered, as the spec has it: a rejected
envelope (C<send_error>, also for a 5xx response) or a rate limited one is
never sent again. Neither are failures of the SDK or its HTTP client (an
unusable URL or proxy, missing TLS modules or certificates, a response too
large to read): the envelope is lost as C<internal_sdk_error> and sending
is not suspended, as such a failure says nothing about Sentry. A broken
configuration, which fails every envelope alike (an unusable URL or
proxy, missing TLS modules or certificates), is warned about once per
process; other such failures are logged with debug only. A retried
envelope may arrive twice if Sentry took it but the connection broke
before its response: Sentry discards an event whose id it already has,
logs, metrics and spans would arrive twice.

While Sentry rate-limits the project (C<X-Sentry-Rate-Limits>, or
C<Retry-After> on status 429), events of the limited categories are
dropped, for at most an hour per response: a longer limit (e.g. of an
exhausted quota) costs a rejected request per hour, while a broken proxy's
header cannot silence the SDK for good. After repeated network errors,
events are dropped for a while (2 seconds, doubling up to 5 minutes),
whichever way they are sent: by the application, by a sender process or in
the background of L<Mojo::IOLoop>. Timeouts in the background of the loop,
which a handler blocking it causes as well, and requests cut short by the
timeout of L</flush> never suspend sending. A forked child keeps the
suspensions of its parent. Whatever is dropped is counted and reported to
Sentry (see L</send_client_reports>).

While Sentry rate-limits, sending is suspended or envelopes pile up, the
SDK also samples fewer traces, so that it adds less to the load on
its own (see L</enable_backpressure_handling>).

For tests of an application, L<Sentry::Test> captures what it sends
instead:

  use Sentry::Test;

  my $sentry = Sentry::Test->start;

  # ... exercise the application, e.g. with Test::Mojo ...

  is $sentry->last_event->{message}, 'something went wrong';
  is_deeply $sentry->discarded_events, [];
  $sentry->clear;

=head1 INTEGRATIONS

Integrations instrument other modules. The default ones are enabled by
L</init> and become active once the application loads the module they
instrument, before or after C<init>; they never load it themselves. Their
own code is loaded only then, too: a CGI script compiles only those it
needs. An
integration that does not fit the installed version of its module warns
once and switches itself off. See L</integrations>,
L</disabled_integrations> and L</default_integrations> to configure them.

Web frameworks and servers:

=over

=item L<Mojolicious::Plugin::SentrySDK>

Plugin for L<Mojolicious> applications.

=item L<CGI::Application::Plugin::Sentry>, L<Sentry::Integration::CGIApplication>

Every L<CGI::Application> (default; the plugin adds initialization from
the application's parameters).

=item L<Plack::Middleware::SentrySDK>

Middleware for PSGI applications.

=item L<Sentry::Integration::FCGI>

FastCGI loops of L<FCGI> and L<CGI::Fast> (default).

=item L<Sentry::Integration::CGI>

The request of a CGI script (default).

=item L<Sentry::Integration::ModPerl>

Every request of a mod_perl 2 server (default).

=item L<Sentry::Integration::NetServer>

The parent of a preforking L<Net::Server>, e.g. Starman's master
(default): sends its logs and metrics while it runs.

=back

Databases, caches, HTTP clients and templates (all default):

=over

=item L<Sentry::Integration::DBI>

Statements, transactions and connections of L<DBI>.

=item L<Sentry::Integration::DBIxClass>

The result sources of L<DBIx::Class> statements, on the spans of the DBI
integration, and its transactions (C<txn_do>) and savepoints.

=item L<Sentry::Integration::MongoDB>

Commands of the official L<MongoDB> driver.

=item L<Sentry::Integration::Elasticsearch>

Requests of L<Search::Elasticsearch>.

=item L<Sentry::Integration::NetLDAP>

Operations of L<Net::LDAP>.

=item L<Sentry::Integration::Redis>

Commands of L<Redis> and L<Redis::Fast>.

=item L<Sentry::Integration::CacheMemcached>

Operations of L<Cache::Memcached>.

=item L<Sentry::Integration::LwpUserAgent>

Requests of L<LWP::UserAgent> (and L<LWP::Simple>, L<WWW::Mechanize>).

=item L<Sentry::Integration::MojoUserAgent>

Requests of L<Mojo::UserAgent>.

=item L<Sentry::Integration::AnyEventHTTP>

Requests of L<AnyEvent::HTTP>.

=item L<Sentry::Integration::GraphQLClient>

Requests of L<GraphQL::Client>: the operation on the span of its HTTP
request, a request that failed as a context of the events of the unit of
work.

=item L<Sentry::Integration::NetApnsSimple>

Push notifications sent with L<Net::APNS::Simple>.

=item L<Sentry::Integration::MojoTemplate>

Rendering of L<Mojo::Template>.

=item L<Sentry::Integration::TemplateToolkit>

Rendering of L<Template> (Template Toolkit).

=item L<Sentry::Integration::HttpTiny>

Requests of L<HTTP::Tiny>, other than the SDK's own.

=item L<Sentry::Integration::SoapLite>

Calls of L<SOAP::Lite>.

=item L<Sentry::Integration::NetFTP>

Commands of L<Net::FTP>.

=item L<Sentry::Integration::NetSMTP>

Commands of L<Net::SMTP>.

=item L<Sentry::Integration::MIMELite>

Messages sent with L<MIME::Lite>.

=item L<Sentry::Integration::HTMLTemplate>

Parsing and rendering of L<HTML::Template>.

=item L<Sentry::Integration::HTMLTemplatePro>

Rendering of L<HTML::Template::Pro>.

=item L<Sentry::Integration::LibXSLT>

Stylesheets of L<XML::LibXSLT>.

=item L<Sentry::Integration::ImageMagick>

Reading, writing and processing images with L<Image::Magick> and
C<Graphics::Magick>.

=item L<Sentry::Integration::NetAmazonS3>

Operations of L<Net::Amazon::S3> and L<Net::Amazon::S3::Client>.

=item L<Sentry::Integration::ArchiveZip>

Reading, writing and extracting archives with L<Archive::Zip>.

=back

Logging (default, see L<Sentry::Integration::Logging>):

=over

=item L<Sentry::Integration::MojoLog>

Messages of L<Mojo::Log>.

=item L<Sentry::Integration::Log4perl>

Messages of L<Log::Log4perl>.

=back

Runtime (default):

=over

=item L<Sentry::Integration::DieHandler>

Stack traces of string exceptions, and exceptions that end the program.

=item L<Sentry::Integration::Modules>

The modules loaded and their versions, as C<modules> of errors and
messages.

=item L<Sentry::Integration::HiddenFrames>

The application's own stack traces (L<Carp>, L<Devel::StackTrace>,
L<Mojo::Exception>) as without the SDK, whose wrappers would be among their
frames.

=item L<Sentry::Integration::MojoIOLoop>

Scopes of callbacks of L<Mojo::IOLoop>, L<Mojo::Promise> and non-blocking
L<Mojo::UserAgent> requests, and their errors.

=item L<Sentry::Integration::AnyEvent>

Scopes of callbacks of L<AnyEvent> watchers, condition variables,
L<AnyEvent::Handle> and L<AnyEvent::DNS>, with any backend.

=item L<Sentry::Integration::Future>

Scopes of callbacks of L<Future>s and of C<await> in async subs of
L<Future::AsyncAwait>.

=item L<Sentry::Integration::IOAsync>

Scopes of callbacks given to L<IO::Async> loops and of the event handlers
of its notifiers, with any loop class.

=item L<Sentry::Integration::Coro>

Scopes of their own for every L<Coro> thread.

=item L<Sentry::Integration::FunctionsToTrace>

Spans for the functions of L</functions_to_trace> (enabled by that option).

=item L<Sentry::Integration::Subprocess>

Commands run with backticks, C<qx//>, L<IPC::Open2>, L<IPC::Open3> and
L<IPC::Cmd> (not C<system> and C<exec>).

=back

=head2 Outgoing HTTP requests

The integrations of HTTP clients (L<Sentry::Integration::HttpTiny>,
L<Sentry::Integration::LwpUserAgent>, L<Sentry::Integration::MojoUserAgent>,
L<Sentry::Integration::AnyEventHTTP>, L<Sentry::Integration::NetApnsSimple>)
record a request as the
L<HTTP client spec|https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/>
says:

=over

=item *

a span (op C<http.client>, while a span is active), named
C<METHOD scheme://host/path>, with the attributes C<url.full> (the whole
URL), C<http.query> (with its C<?>; the values of both only with
L</send_default_pii>), C<http.request.method>,
C<server.address>, C<server.port>, C<http.response.status_code> and
C<http.response.body.size>; its status is C<error> from 400 on and for a
request that failed without response. A request outside of any span gets
none; the client report counts it as C<no_parent_span>
(L<spans|https://develop.sentry.dev/sdk/telemetry/spans/#client-reports>).

=item *

a breadcrumb (type and category C<http>) with C<url> (without query),
C<http.query>, C<http.request.method>, C<http.response.status_code> and
C<http.response.body.size>, at level C<info> for 2xx and 3xx,
C<warning> for 4xx and C<error> for 5xx.

=item *

an error for a failed request (5xx), see L</capture_failed_requests>.

=back

Requests to the endpoints of the L</dsn> (below C</api/E<lt>project idE<gt>/>
on its host and port) are left alone, whoever sends them: no span,
breadcrumb, trace headers or error event, as the spec asks.

URLs are recorded without credentials, with the values of sensitive
parameters of query and fragment filtered
(L<URLs|https://develop.sentry.dev/sdk/foundations/client/data-collection/#urls>),
and without L</send_default_pii> with the path segments that look like
tokens (UUIDs, hex ids, long random strings) replaced by C<*>, e.g.
C<https://example.com/reset/*>. Requests carry the trace headers, see
L</"DISTRIBUTED TRACING">.

Own integrations are written with L<Sentry::Integration::Base>.

=head1 RELEASE HEALTH

With a L</release>, the SDK sends
L<sessions|https://develop.sentry.dev/sdk/telemetry/sessions/>, from which
Sentry shows the health of a release: how many runs or requests had errors,
died of an unhandled one or crashed, by sessions and by users. This needs no
configuration (L</auto_session_tracking>).

=over

=item web applications

Each request is a session (request mode, see
L<session modes|https://develop.sentry.dev/sdk/telemetry/sessions/#session-modes>):
an error event captured during the request makes it errored, an exception
the request died with (which the integrations capture as unhandled)
C<unhandled>, as the process went on; C<crashed> only if the process died
of it (e.g. under CGI, or a FastCGI loop without C<eval>; see
L<terminal states|https://develop.sentry.dev/sdk/telemetry/sessions/#terminal-session-states>
and L<Sentry::Integration::DieHandler>). Sessions are counted per minute,
user (see L</"set_user">), release and environment and sent as
C<sessions> items once a minute, with every L</flush> and at exit, like the
periodic session flusher of
L<pre-aggregation|https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation>.
Where a sender process sends (PSGI servers and FastCGI loops, see
L</background_sender>), each worker hands over the count of a request as
it ends and the sender process counts on: it sends once a minute also while
the worker waits for its next request, and when the worker ends, however it
ends. Workers waiting in an event loop send once due: the daemons and
preforking workers of L<Mojolicious::Plugin::SentrySDK> and L<AnyEvent>
loops (Twiggy, see L<Sentry::Integration::AnyEvent>). Elsewhere (mod_perl,
C<< background_sender => 0 >>) nothing runs while a worker waits for
requests, as the SDK uses neither threads nor signals: it sends at the end
of a request a minute or more after the first pending one, so an idle
worker keeps its counts until its next request or its exit. A process
ended by a signal it does not handle never reaches its exit and loses what
it kept: Twiggy has no handler
for C<TERM>, the signal of systemd and C<docker stop>, so give it one:

  # app.psgi; our: a "my" variable is gone once the file is loaded
  our $stop = AE::signal TERM => sub { exit };

This works with every web integration: Plack (any PSGI server, preforking ones
too), Mojolicious (its daemons, also prefork and
hypnotoad), mod_perl, FastCGI and CGI::Application under CGI.

=item other programs

Scripts, cron jobs, workers: the run of the program is one session
(application mode), started by L</init> and ended at exit, as C<exited>, as
C<unhandled> after an error captured as unhandled that the program survived
(e.g. one of a L<Mojo::IOLoop> callback), or as C<crashed> after an
uncaught exception, which ends it at once; it counts the errors captured
meanwhile. Its state is sent as C<session> items: its start a minute
after it began (by then a program serving requests has told so), and from
then on with each event that changes it, and at exit (or by L</close>).
The SDK has no timer: event loops send the start while they wait, else the next event or L</flush> does. A
crash goes with the event of the exception at once: both arrive, also if
sending at exit fails. Sentry takes no update of a session that started
more than five days before, so the session of a long-running program (a
daemon, a queue worker) lasts at most a day: with the first event or
event loop pass after that, it ends as C<exited> and the program goes on
in a new one. A child forked without C<exec> does not end the session of
its parent. A program that turns out to serve web requests sends no
session of its own, only those of the requests: also the parent process of
preforking servers, which serves none itself. Applications with
L<Mojolicious::Plugin::SentrySDK> count as web applications from the start:
their commands (hypnotoad hot deploys and stops, C<routes>, C<eval>, job
queue workers) send no session.

=back

Events at level C<error> or C<fatal> count as errors (an event without
level is one at C<error>), also log records the logging integrations
capture as events, but messages (L</capture_message>) never do, not even
with an exception; an exception at level C<warning> does not count either
(see
L<error counting|https://develop.sentry.dev/sdk/telemetry/sessions/#error-counting>).
Events dropped by L</ignore_errors>, event processors or L</before_send> do
not count, those dropped by rate limits do, and so do those dropped by
L</sample_rate>, which runs after L</before_send> (see
L<session update filtering|https://develop.sentry.dev/sdk/telemetry/sessions/#session-update-filtering>);
a crash sampling drops is sent without its event. One deviation on
purpose: a process that dies of an exception ends its session as
C<crashed> even if a filter dropped the exception's event. The process is
gone whatever the filter says; dropping the event must not make the
release look healthier than it is. A program that is killed
(C<kill -9>, C<POSIX::_exit>) sends no end of its session (a start sent
before counts as healthy), nor does a request the integration never sees
the end of.

A session names its user by the C<id> of L</set_user>, else the
C<username>, else the C<email> (as C<did>), whatever L</send_default_pii>
says; set an id to send no address there. Sentry hashes it before storing
it and computes the crash-free rate of users from it, for requests, too
(see
L<pre-aggregation|https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation>).
The attributes of a session must not change once it was sent
(L<spec|https://develop.sentry.dev/sdk/telemetry/sessions/#attribute-immutability>):
a user set later ends the session of a program, which goes on in a new
one with that user from its next event or event loop pass.

Sessions are rate limited and counted in client reports as data category
C<session>.

=head1 CRON MONITORING

L<Cron monitors|https://docs.sentry.io/product/crons/> tell when a job
did not run, failed, or ran too long. A job checks in when it starts
(C<in_progress>) and when it ends (C<ok> or C<error>, with its duration),
see L<check-ins|https://develop.sentry.dev/sdk/telemetry/check-ins/>:

  # e.g. a script run by cron
  Sentry::SDK->monitor(
    'nightly-report',
    sub { build_report() },
    {
      schedule       => { type => 'crontab', value => '0 2 * * *' },
      checkin_margin => 10,           # minutes
      max_runtime    => 60,           # minutes
      timezone       => 'Europe/Berlin',
    }
  );

The monitor configuration is optional; with it, Sentry creates the
monitor of the slug, or updates it (upsert). Check-ins carry release,
environment and the trace of the code running (L</"DISTRIBUTED TRACING">),
pass no hooks (L</before_send> is for errors), and are rate limited and
counted in client reports as data category C<monitor>.

=head1 LOGS

L</logger> sends L<logs|https://develop.sentry.dev/sdk/telemetry/logs/>,
each linked to the trace and the active span, with attributes, and
searchable in Sentry's Logs view.
Calling it is the decision to send; the logging integrations send what the
application logs only with L</enable_logs>. L</before_send_log> filters and
changes them.

Logs are not sent one by one but in batches of up to 100, the most the
L<spec|https://develop.sentry.dev/sdk/telemetry/logs/#buffering> allows
per envelope. A batch is sent when it is full, when the next log comes
L</batch_flush_interval> seconds (default 5) or more after the first of the
batch, at L</flush> and L</close>, and when the process exits. Servers
that wait for requests send it once due: Mojolicious' event loop checks
every few seconds, the sender process of FastCGI and PSGI workers (see
L</SENDING>) gets the logs of each request as it ends and batches those
of many requests. A killed process (e.g. by SIGKILL) loses its batch: a
Mojolicious worker the logs of up to one L</batch_flush_interval>, a
sender process those it holds, which the client reports count. Under other servers (CGI, mod_perl without
L</background_sender>) a request sends what it collected as it ends,
after the response, like events: nothing else would until the next
request. Without a thread there is no timer: a script that idles keeps
what it collected until one of these. A
forked child does not send what its parent collected. Batches take the
same way to Sentry as events (see L</SENDING>); Sentry's rate limits for
logs apply, discarded logs are counted in the client reports.

=head1 METRICS

L</metrics> sends
L<metric values|https://develop.sentry.dev/sdk/telemetry/metrics/>:
counters, gauges and distributions, linked to the trace and the active
span like logs, and shown in Sentry's Metrics view. L</before_send_metric>
filters and changes them. They are sent in batches of up to 100, the size
the L<spec|https://develop.sentry.dev/sdk/telemetry/metrics/#buffering>
suggests, at the same times as logs (see L</LOGS>); Sentry's rate limits
for metrics apply. L<Sentry::Unit> has constants of the units Sentry
supports.

=head1 FUNCTIONS

=head2 init

  Sentry::SDK->init(\%options);

Initializes the SDK: creates the client from the options below and sets
up the integrations. Call it once, as early as possible: at the start of a
script, in the startup file of a server (before it forks its workers), or
let a framework plugin do it (L<Mojolicious::Plugin::SentrySDK>,
L<CGI::Application::Plugin::Sentry>, L<Plack::Middleware::SentrySDK>).
L<Sentry::SDK::Manual> shows the setup for each kind of application.

Calling C<init> again replaces the client; the previous one is flushed
and closed.

Options not given are read from C<SENTRY_*> environment variables where
noted (C<SENTRY_DSN>, C<SENTRY_RELEASE>, C<SENTRY_ENVIRONMENT>,
C<SENTRY_DIST>, C<SENTRY_SERVER_NAME>, C<SENTRY_SAMPLE_RATE>,
C<SENTRY_TRACES_SAMPLE_RATE>, C<SENTRY_MAX_BREADCRUMBS>,
C<SENTRY_SEND_DEFAULT_PII>, C<SENTRY_SEND_IN_TESTS>, C<SENTRY_ENABLE_LOGS>;
C<SENTRY_DEBUG> see
L</debug>), and validated
like options; empty ones count as unset. Variables missing from C<%ENV>,
e.g. in a FastCGI request, whose parameters replace C<%ENV>, are taken from
the environment of the process as it was when the SDK was loaded: deleting
one from C<%ENV> does not unset it, setting it empty does.

Without a DSN, C<init> says so in a CGI or FastCGI request (once per
process), under mod_perl, and otherwise with L</debug>. An empty C<dsn>
option turns the SDK off without that message.

C<init> dies on invalid values, of options and of the C<SENTRY_*>
variables it takes (those of options not given), naming each option or
variable, its value and what it takes, e.g. C<Invalid option
max_request_body_size, 'never': not one of none, small, medium, always>: a
misconfigured SDK would run on as if configured. Unknown options are
ignored with a warning (once per process); with L</debug>, C<init> dies on
them, so that a misspelled one is noticed while developing. The
L<CGI::Application::Plugin::Sentry>, which initializes the SDK at the
first request, logs the error instead and serves the request without
Sentry. The client keeps the options it uses, see
L<Sentry::Client/"get_options">.

Options that turn something on or off take Perl's booleans (C<1>, C<0>,
C<''>, C<undef>, C<!!1>, C<!!0>), JSON booleans (L<JSON::PP::Boolean>, as
configuration files decode them) and the words C<true>, C<t>, C<yes>, C<y>,
C<on>, C<false>, C<f>, C<no>, C<n>, C<off> (any case).
Other values, e.g. C<"disabled"> or C<2>,
are invalid: a string like C<"false"> would otherwise be true.

The options by topic:

=over

=item Basics

L</dsn>, L</release>, L</environment>, L</dist>, L</server_name>,
L</debug>, L</auto_session_tracking>, L</send_in_tests>

=item Errors

L</sample_rate>, L</before_send>, L</ignore_errors>, L</attach_stacktrace>,
L</include_source_context>, L</source_context_exclude>,
L</group_by_context_line>, L</include_local_variables>, L</project_root>,
L</"in_app_include, in_app_exclude">, L</before_breadcrumb>,
L</max_breadcrumbs>, L</max_attachment_size>, L</capture_failed_requests>,
L</failed_request_status_codes>, L</failed_request_targets>

=item Tracing

L</traces_sample_rate>, L</traces_sampler>, L</before_send_span>,
L</ignore_spans>, L</trace_health_checks>, L</trace_ignore_status_codes>,
L</trace_options_requests>, L</template_span_min_duration_ms>,
L</functions_to_trace>,
L</"enable_db_query_source, db_query_source_threshold_ms">,
L</"enable_http_request_source, http_request_source_threshold_ms">,
L</trace_propagation_targets>, L</propagate_traceparent>, L</org_id>,
L</strict_trace_continuation>,
L</trust_incoming_sampling>, L</enable_backpressure_handling>

=item Logs and metrics

L</enable_logs>, L</before_send_log>, L</before_send_metric>,
L</batch_flush_interval>, L</context_tags>

=item User feedback

L</before_send_feedback>

=item Privacy

L</send_default_pii>, L</denylist>, L</pii_denylist>, L</event_scrubber>,
L</max_request_body_size>, L</record_sql_params>

=item Limits of event data

L</max_value_length>, L</"normalize_depth and normalize_max_breadth">

=item Integrations

L</integrations>, L</default_integrations>, L</disabled_integrations>

=item Sending

L</transport>, L</background_sender>, L</http_timeout>,
L</shutdown_timeout>, L</transport_queue_size>,
L</transport_compression_level>, L</send_client_reports>,
L</"http_proxy, https_proxy">, L</ca_certs>

=back

=head3 dsn

  Sentry::SDK->init({ dsn => 'https://<key>@<org>.ingest.sentry.io/<project>' });

Where to send the events, as shown in the project's settings in Sentry
(I<Client Keys (DSN)>). Defaults to the C<SENTRY_DSN> environment variable.
Without a DSN (and without L</transport>) the SDK captures and sends
nothing; an empty string turns it off on purpose, without a warning.

=head3 send_in_tests

  Sentry::SDK->init({ dsn => ..., send_in_tests => 1 });

While tests run under a test harness (C<prove> and C<yath> set
C<HARNESS_ACTIVE>), the SDK sends nothing to a DSN on another host, so that
a DSN in the environment of a developer or of CI does not fill a project
with the errors of tests: it is disabled, as without DSN
(L<disabled SDK|https://develop.sentry.dev/sdk/foundations/client/#concepts>),
and debug output says why. L<Sentry::Test>, a L</transport> of the test's
own and a DSN on C<localhost> or a loopback address (as of
L<Sentry::Test::Server>) work as ever; tests that mock the HTTP transport
(or HTTP::Tiny) under a DSN of another host see nothing sent, and
C<capture_*> return C<undef>. Set to true, also with the environment
variable C<SENTRY_SEND_IN_TESTS>, to send all the same, e.g. from
end-to-end tests to a Sentry of their own or to a mock: the SDK then acts
as deployed, and also detects the L</release>.

=head3 release

The version of the application, e.g. a version number or a commit id, so
that Sentry can tell in which release an error appeared and when it was
fixed. Defaults to the C<SENTRY_RELEASE> environment variable, else to
what the deployment tells: with L</project_root> given (as by
L<Mojolicious::Plugin::SentrySDK>), the first line of its F<REVISION> file
(as Capistrano writes it), else the commit checked out in its F<.git>
(read from git's files, without running git); else the commit CI systems
and platforms set in C<CI_COMMIT_SHA>, C<GITHUB_SHA>, C<SOURCE_VERSION> or
C<HEROKU_SLUG_COMMIT> (commit ids only). The files are read once per
process and C<project_root>: a worker keeps the release of the code it
loaded when a deploy switches the directory. Debug output says where the
release came from, or why a source was passed over. Under a test harness
none is detected (see L</send_in_tests>): events of tests stay the same in
a checkout and in CI. With a release, L</"RELEASE HEALTH"> sessions are
sent; an empty C<release> sets none and detects none. Sentry strips
releases with control characters (e.g. newlines, tabs), slashes or
backslashes, longer than 200 bytes of UTF-8, or named C<.>, C<..> or
C<latest> from events (see
L<sentry-release-parser|https://github.com/getsentry/sentry-release-parser>):
init dies on such a C<release> or C<SENTRY_RELEASE>.

=head3 environment

A name such as C<production> or C<staging>, to tell events of the same
release in different deployments apart. Defaults to the
C<SENTRY_ENVIRONMENT> environment variable, else C<production>. Sentry
strips environments with control characters, slashes or backslashes,
longer than 64 bytes of UTF-8, or named C<.>, C<..> or C<None> (in any
case) from events: init dies on such an C<environment> or
C<SENTRY_ENVIRONMENT>.

=head3 dist

The distribution of the release, e.g. a build number, for releases that
are built more than once. Defaults to the C<SENTRY_DIST> environment
variable, else unset.

=head3 auto_session_tracking

Whether the SDK sends sessions for L</"RELEASE HEALTH"> on its own, of the
program and of each web request (L<auto session
tracking|https://develop.sentry.dev/sdk/telemetry/sessions/#auto-session-tracking>).
Default: 1. Sessions need a L</release>.

=head3 traces_sample_rate

  Sentry::SDK->init({ traces_sample_rate => 0.2 });

A number between 0 and 1: the share of root spans (with their children)
that is sent (0.2: one in five). Setting it, or L</traces_sampler>,
enables tracing (see L</TRACING>); unset, no span is sent, but traces are
still passed on (see L</DISTRIBUTED TRACING>). Defaults to the
C<SENTRY_TRACES_SAMPLE_RATE> environment variable. A root span continuing
an incoming trace follows the caller's decision instead.

=head3 functions_to_trace

  Sentry::SDK->init({
    functions_to_trace => [
      { qualified_name => 'My::Report::render' },
      { qualified_name => 'My::Mailer::send', op => 'mail.send' },
    ],
  });

Functions to record a span for whenever they are called while a span is
active: C<qualified_name>, and
optionally the C<op> (default C<function>) and C<description> (default the
qualified name) of the span. The span is the active one during the call,
so spans of what the function does nest in it. Functions are wrapped at
C<init>, or once their package is loaded as a module; code references
taken before C<init> and packages defined later in files of another name
are not traced, so call C<init> early (see
L<Sentry::Integration::FunctionsToTrace>).

=head3 traces_sampler

  Sentry::SDK->init({
    traces_sample_rate => 0.1,
    traces_sampler     => sub ($context) {
      return 0 if ($context->{'url.full'} // '') =~ m{/health\z};
      return $context->{default_sample_rate};
    },
  });

Decides per root span with which rate it is sampled, and enables tracing
(L<tracesSampler|https://develop.sentry.dev/sdk/telemetry/spans/#tracessampler>).
Called with the L<sampling
context|https://develop.sentry.dev/sdk/telemetry/traces/#sampling-context>:
the attributes the root span starts with (e.g. C<sentry.op>),
C<transaction_context> (C<name>, C<op>, C<source>, C<origin>, C<data>
(those attributes), C<trace_id>, C<parent_span_id> of an incoming trace and
C<parent_sampled>), C<parent_sampled> (the decision of an incoming trace, 1
or 0, if any), C<parent_sample_rate> (the rate the incoming trace was
sampled with, from its C<baggage>, if any), C<default_sample_rate> (the
rate the SDK would take without sampler, see below) and, for a request the
framework integrations serve, the request: the scrubbed attributes its root
span starts with (see L</TRACING>), and over them the request unscrubbed,
which stays in the process: C<url.full> (without query string),
C<url.query>, C<http.request.method> and C<< http.request.header.<name> >>
of every header (lowercase names, lists of strings). This is where requests
are dropped by headers the root span does not carry, or by their unscrubbed
values; L</ignore_spans> drops them by the attributes the root span starts
with.

Returns a rate from 0 to 1. Anything else samples nothing with a warning:
C<undef>, strings, and booleans (JSON booleans and Perl's false C<''>;
Perl's true is the number 1): the spec deprecates booleans for removal
(L<traces|https://develop.sentry.dev/sdk/telemetry/traces/#tracessampler>)
and requires a float
(L<spans|https://develop.sentry.dev/sdk/telemetry/spans/#tracessampler>).
An error of the callback samples nothing, too. These count as
C<sample_rate>, an error as C<callback_error>, in the client reports. Takes precedence over the
decision of an incoming trace and L</traces_sample_rate>: a sampler that
only drops some requests returns C<default_sample_rate> for the others.
Its rate and decision go into the dynamic sampling
context of the trace, also into an incoming one. That deviates on purpose
from
L<freezing|https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#freezing-dsc>,
which passes an incoming context on as it is: then its C<sampled> could
contradict C<sample_rand> and the rate, which
L<footnote 4|https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#dsc-specification>
forbids (C<< sample_rand < sample_rate >> if and only if sampled).

C<default_sample_rate> is what the SDK takes without sampler: with a
decision of an incoming trace, the rate the caller sampled with (else 1
for sampled, 0 for not), otherwise L</traces_sample_rate>, otherwise 0.
Returned unchanged, the SDK decides as without sampler: it inherits the
caller's decision fully, so that traces across services stay complete,
also under backpressure, and leaves the incoming dynamic sampling context
as it is (see
L<sampling|https://develop.sentry.dev/sdk/telemetry/traces/#sampling>:
the sampler may keep the parent's decision). Any other rate is lowered
under backpressure (see L</enable_backpressure_handling>).

=head3 enable_backpressure_handling

  Sentry::SDK->init({ enable_backpressure_handling => 0 });

While the transport is unhealthy, traces are sampled less, as
L<backpressure|https://develop.sentry.dev/sdk/telemetry/traces/backpressure/>
describes: with the first root span and then at most every 10 seconds, when
a root span starts, the SDK checks whether Sentry rate-limits spans or
everything (not a limit of other categories such as logs, which would
sample traces down that Sentry still takes), sending is suspended after
network errors (see L</SENDING>), or envelopes pile up: the sender process
has L</transport_queue_size> of them waiting or its socket takes no more,
or L<Mojo::IOLoop> has as many requests pending as it takes. Each check
that finds one of these halves the sample rate once more, down to 1/1024 of
it; the first check that finds none restores it. The rate of
L</traces_sample_rate> and of L</traces_sampler> is lowered alike; the
dynamic sampling context carries the lowered rate, also an incoming one. An
incoming trace's decision is followed as it is (also by a
L</traces_sampler> returning C<default_sample_rate>), as L<the
spec|https://develop.sentry.dev/sdk/foundations/trace-propagation/#propagated-random-value>
demands: incoming decisions are fully inherited. Root spans dropped that
way, which the rate alone would have kept, are counted as C<backpressure>
in the client reports (see L</send_client_reports>). Each process, also
each worker a server forks, judges its own transport. Enabled by default; 0
samples as configured whatever the state of the transport. Custom
transports report their health with L<Sentry::Transport/"is_healthy">.

=head3 send_default_pii

Set to a true value to send personal data with request data: cookies
(those with sensitive names filtered; the C<Cookie> and C<Set-Cookie>
headers, which hold them all, are always filtered),
forwarding headers with client IPs, the headers with
which authenticating proxies pass on the user (e.g. C<X-Forwarded-User>,
C<X-Amzn-Oidc-Data>) and C<REMOTE_ADDR>; the ids and tokens in the keys
of cache and Redis spans and breadcrumbs (e.g. session ids) and the
tokens in the paths of outgoing requests (e.g. of a password reset link)
and mail addresses in the paths of incoming and outgoing requests,
which are C<*> without (in span and transaction names always); query
values that are mail addresses, C<[Filtered]> without; and the queries of database spans and breadcrumbs as they are, in
C<db.query.text> (SQL with its literals, MongoDB commands and LDAP filters
with their values), parameterized without. Span names never hold them,
as server-side scrubbing does not read names. Disabled by default. Credentials (authorization headers, and
parameters, headers or cookies whose names contain e.g. C<password>,
C<secret>, C<token>, C<key> or C<session>, see L<Sentry::DataScrubber>)
are always replaced by C<[Filtered]>. Of the
process environment only C<SERVER_NAME> and C<SERVER_PORT> (and
C<REMOTE_ADDR> with this option) are sent. Sessions name their user
regardless of this option, by id, username or email address, as their
distinct id (C<did> of the
L<sessions spec|https://develop.sentry.dev/sdk/telemetry/sessions/#session-update-payload>,
see L</"RELEASE HEALTH">).

Defaults to the C<SENTRY_SEND_DEFAULT_PII> environment variable, which takes
the words C<true>, C<t>, C<yes>, C<y>, C<on> or C<1> and
C<false>, C<f>, C<no>, C<n>, C<off> or C<0> (any case); other values make
C<init> die, unless the option is given. So one application of a
host can send personal data without changing its code.

=head3 denylist

  Sentry::SDK->init({ denylist => ['customer_id', qr/\Ainternal-/i] });

Further names of parameters, headers, cookies and keys whose values are
always replaced by C<[Filtered]>, in addition to the built-in list (see
L<Sentry::DataScrubber>), in what the SDK collects, where it collects it:
the request data, the data and messages of its breadcrumbs, the attributes
of its spans, what its logging integrations log, and the variables of
stack traces. Not in what the application sets: the user, C<extra>,
contexts, tags, its own breadcrumbs, span attributes, messages, logs and
metrics are sent as they are set, as the spec demands
(L<user-set data|https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing>);
use L</before_send>, L</before_send_span>, L</before_breadcrumb>,
L</before_send_log> or L</before_send_metric> to filter them. Strings match
names equal to them apart from case and
separators, regexes are matched against the name. The session cookie of
L<Mojolicious::Plugin::SentrySDK>, whatever its name, is filtered
automatically in what the SDK collects of its requests.

Lists of named arguments (C<< (user => 'jane', password => '...') >>) are
scrubbed like hashes. Values are inspected for a few forms of credentials
only (see L<Sentry::DataScrubber/"text">): in the strings of the data
scrubbed by name, in the message of the events and breadcrumbs of the
integrations (e.g. what L<Mojo::Log> or L<Log::Log4perl> logged) and in the
body of their logs, URLs lose user info and the values of sensitive query
and fragment parameters, and bearer tokens, basic credentials, passwords of
DBI data sources and private keys become C<[Filtered]>. Anything else is
sent as it is: a password in a message, the value of an exception, the
description of a span, tags and contexts, a token in free text, a credit
card number under a harmless key. The spec leaves such content rules to
L<server-side scrubbing|https://develop.sentry.dev/sdk/foundations/data-scrubbing/#server-side-scrubbing>:
configure Sentry's server-side data scrubbing (the I<Security & Privacy>
settings of the project, or rules of a Relay of your own) as the safety net
for values.

=head3 pii_denylist

  Sentry::SDK->init({ pii_denylist => ['birth_date', qr/\Aphone/i] });

Names of personal data, matched like those of L</denylist> and filtered
in the same places, in what the SDK collects, but only without
L</send_default_pii>; with it they are sent. Empty by default: the keys
C<ip_address> and C<remote_addr>, the client IP headers (e.g.
C<X-Forwarded-For>, C<X-Real-IP>) and the proxy user headers are built in
already (see L<Sentry::DataScrubber>).
What the application sets is sent as it is set, whatever
L</send_default_pii> says: the user of L</set_user> (e.g. its
C<username>, C<email> or C<ip_address>, also in the attributes of logs and
metrics), L<set_extra|/"set_extra, set_extras">, L</set_context>, tags
and attributes.

=head3 event_scrubber

  Sentry::SDK->init({
    event_scrubber => Sentry::DataScrubber->new(denylist => ['customer_id']),
  });

What scrubs the variables of stack trace frames of events before
L</before_send>: an object with an C<event> method (see
L<Sentry::DataScrubber/"event">), which gets the event and returns the
scrubbed copy. Defaults to a L<Sentry::DataScrubber> with L</denylist>,
L</send_default_pii> and L</max_request_body_size>. A false value other
than C<undef> (e.g. C<0>) turns this scrubbing off. What the SDK collects
otherwise (request data, breadcrumbs, span attributes, logged messages) is
scrubbed when it collects it, by those options, whatever this one is.

=head3 max_request_body_size

How much of a request body (form parameters, JSON) to send: C<none>, C<small>
(up to 1000 bytes), C<medium> (up to 10000 bytes, default) or C<always>,
the values of the
L<spec|https://develop.sentry.dev/sdk/foundations/client/configuration/#request-body-size>.
Bodies above the limit are left out entirely. It limits the GraphQL response
L<Sentry::Integration::GraphQLClient> sends with L</send_default_pii> as
well.

=head3 record_sql_params

Set to a true value to record the bind values of SQL statements in
breadcrumbs and spans of the DBI integration. Disabled by default, as bind
values may contain credentials or personal data. Useful while debugging an
issue.

=head3 enable_db_query_source, db_query_source_threshold_ms

  Sentry::SDK->init({ db_query_source_threshold_ms => 50 });

As the L<tracing
options|https://develop.sentry.dev/sdk/telemetry/traces/#enabledbquerysource>
of these names describe: spans of database queries taking longer than
C<db_query_source_threshold_ms> (default 100) name the code of the
application that ran them, the innermost frame of application code (see
L</"in_app_include, in_app_exclude">), as C<code.file.path>,
C<code.line.number> and C<code.function.name> (fully qualified). Sentry's
Queries insight shows it with the query. Enabled by default; set
C<enable_db_query_source> to 0 to disable it.

=head3 enable_http_request_source, http_request_source_threshold_ms

  Sentry::SDK->init({ http_request_source_threshold_ms => 500 });

As the L<tracing
options|https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource>
of these names describe: spans of outgoing HTTP requests whose response
took longer than C<http_request_source_threshold_ms> (default 100) name the
code of the application that sent them, like
L</"enable_db_query_source, db_query_source_threshold_ms">: the innermost
frame of application code where the request started, also for clients
whose response arrives in an event loop (L<Mojo::UserAgent>,
L<AnyEvent::HTTP>), as C<code.file.path>, C<code.line.number> and
C<code.function.name> (fully qualified). Enabled by default; set
C<enable_http_request_source> to 0 to disable it.

=head3 trace_propagation_targets

  Sentry::SDK->init({
    trace_propagation_targets => ['api.example.com', qr{^https://internal\.}],
  });

The outgoing HTTP integrations add the C<sentry-trace> and C<baggage>
headers to requests, so that the receiving service can continue the trace
(see L</DISTRIBUTED TRACING>). This option limits them to URLs matching
one of the given targets, as
L<the spec|https://develop.sentry.dev/sdk/foundations/trace-propagation/#tracepropagationtargets>
says: a string matches URLs containing it (case-sensitive), a regex
matches URLs it matches. An empty list (C<< [] >>) sends the headers
nowhere.

By default the headers are added to all requests:
third-party services the application calls (payment providers, public
APIs) get them, too. They hold the trace id, the span id and the sampling
decision, and in C<baggage> the release, environment, organization id,
public key of the DSN, name of the root span (unless made from a URL) and
sampling values of the service that started the trace; nothing about the
user or the request.

A string is matched anywhere in the URL: C<api.example.com> also matches
C<https://elsewhere.example/?next=api.example.com> and
C<https://api.example.com.elsewhere.example/>, which hands the trace to a
third party. To keep it to your own services, list them as regexes
anchored at scheme and host:

  Sentry::SDK->init({
    trace_propagation_targets =>
      [qr{\Ahttps://(?:[\w-]+\.)*example\.com(?::\d+)?(?:[/?#]|\z)}],
  });

This matches C<https://example.com/> and C<https://api.example.com:8443/x>,
not C<https://example.com.elsewhere.example/>,
C<https://example.com@elsewhere.example/> or
C<https://elsewhere.example/?example.com>.

=head3 propagate_traceparent

  Sentry::SDK->init({ propagate_traceparent => 1 });

Also add the W3C Trace Context header C<traceparent> to outgoing requests,
where the C<sentry-trace> header goes (see L</trace_propagation_targets>),
so that services traced with OpenTelemetry continue the trace (see
L<propagateTraceparent|https://develop.sentry.dev/sdk/foundations/trace-propagation/#spec-propagate-traceparent>).
Its flags are C<01> for a sampled trace, C<00> otherwise. Disabled by
default, as the spec says.

=head3 org_id

  Sentry::SDK->init({ org_id => '1234' });

The id of the Sentry organization. It defaults to the one in the host of
a DSN of sentry.io (C<o1234.ingest.sentry.io>); set it for a
self-hosted Sentry and when events go through a local Relay, whose DSN
has no organization in its host. Incoming traces of another organization
are not continued, as their ids and sampling decision mean nothing to
this one.

=head3 strict_trace_continuation

  Sentry::SDK->init({ strict_trace_continuation => 1 });

Also not continue incoming traces whose organization is unknown, or with
an organization when this SDK knows none. Disabled by default.

=head3 trust_incoming_sampling

  Sentry::SDK->init({ trust_incoming_sampling => 0 });

Whether a continued trace keeps the sampling of the caller: its decision
(the C<-1> or C<-0> of C<sentry-trace>), its random number
(C<sentry-sample_rand>) and the rest of its dynamic sampling context in
C<baggage>. Enabled by default, as the
L<spec|https://develop.sentry.dev/sdk/telemetry/traces/> wants. Anyone
can send these headers, though: a client of a public service could have
every one of its requests sampled, with C<-1> or with a C<sample_rand>
near 0, which also passes a L</traces_sampler> that ignores
C<parent_sampled>, as the spec suggests for this. Disabled, the service
still continues the trace (its id and parent span), but samples like the
head of the trace: with its own random number and L</traces_sample_rate>
or L</traces_sampler>, which get no C<parent_sampled> or
C<parent_sample_rate> (and a C<default_sample_rate> of
L</traces_sample_rate>), and passes on a
dynamic sampling context of its own. Unlike L</org_id> and
L</strict_trace_continuation>, which decide whether a trace is continued
at all, this decides only its sampling. The spec has no such option.

=head3 project_root

  Sentry::SDK->init({ project_root => '/srv/my-app' });

The application's directory: stack trace frames of files below it are
application code, and their file names are sent relative to it. A file
counts as below it also if only their real paths say so (symbolic links
resolved, once per directory). Defaults to the working directory at
C<init>; when L<Mojolicious::Plugin::SentrySDK> initializes the SDK, to
the application's home. Below the root directory F</>, the working
directory of many daemons, every file is, and names stay absolute. Given,
it is also where the L</release> is detected.

=head3 http_proxy, https_proxy

  Sentry::SDK->init({ https_proxy => 'http://proxy.example.com:3128' });

The HTTP proxy to send through (L<HTTP
proxy|https://develop.sentry.dev/sdk/foundations/transport/#http-proxy>):
an https DSN uses C<https_proxy>, else C<http_proxy>; a plain http DSN uses
C<http_proxy>. An empty string means no proxy. Unset, the proxy comes from
the environment of the DSN's scheme: C<https_proxy> or C<HTTPS_PROXY>,
C<http_proxy> or C<HTTP_PROXY>, then C<all_proxy> or C<ALL_PROXY>, unless
C<no_proxy> or C<NO_PROXY> lists the Sentry host. In CGI requests clients
can set C<HTTP_PROXY>, so C<CGI_HTTP_PROXY> takes its place, as in
L<HTTP::Tiny>; on Windows, whose environment ignores case, also that of
C<http_proxy>. Only C<http://> proxies are supported; others are ignored
with a warning.

=head3 ca_certs

  Sentry::SDK->init({ ca_certs => '/etc/ssl/my-ca.pem' });

A file of the certificates to trust for an https DSN, e.g. of the
certificate authority of a self-hosted Sentry. Defaults to the certificates
L<IO::Socket::SSL> uses: C<SSL_CERT_FILE> or C<SSL_CERT_DIR>, else those of
OpenSSL, else L<Mozilla::CA>. If that is only a directory, sending without
a running L<Mojo::IOLoop> (with L<HTTP::Tiny>) also trusts a bundle file:
Mozilla::CA or the system's. Certificates are always verified.

=head3 http_timeout

  Sentry::SDK->init({ http_timeout => 1 });

The seconds an event may take to be sent where the application waits for it
(with L<HTTP::Tiny>, see L</flush>), from connecting through the TLS
handshake to the response: default 2. Name resolution is not limited:
looking up the DSN's host takes as long as the system's resolver lets it
(with glibc's defaults up to 5 seconds per name server and attempt, see
C<timeout> and C<attempts> in L<resolv.conf(5)>), as L<HTTP::Tiny> asks it
without timeout, and a timeout of its own would take a signal or a process
per request. Workers with a sender process (see L</SENDING>) wait for it at
most L</shutdown_timeout> at exit; elsewhere a reliable resolver, a short
resolver timeout or an IP address in the DSN keep a failing DNS from
holding the application. Where the application waits for a request, its
retries (see L</SENDING>) stay within this time as well, but for name
resolution; in a sender process, each attempt gets this time, within the
30 seconds all its retries take. A request taking longer counts as
failed, and after repeated failures the SDK drops events for a
while (see L</SENDING>) instead of letting an unreachable Sentry slow down
every request. A slow but successful response is no failure. Requests in
the background of L<Mojo::IOLoop> get generous timeouts instead (10 seconds
to connect, 30 for the response), since a handler blocking the loop for a
while must not make them fail.

=head3 transport_compression_level

  Sentry::SDK->init({ transport_compression_level => 0 });

Envelopes of 30 KB or more are sent gzip-compressed
(C<Content-Encoding: gzip>) with this level, from 1 (fastest) to 9
(smallest); the default is zlib's 6. Smaller ones, the usual events, are
sent as they are: Sentry mostly runs close to the
applications, where compressing them would cost CPU time for nothing. 0
sends every envelope uncompressed.

=head3 send_client_reports

  Sentry::SDK->init({ send_client_reports => 0 });

The SDK tells Sentry how many events and spans it dropped and
why (sampling, L</before_send>, rate limits, network errors, full queues
and others; see
L<client reports|https://develop.sentry.dev/sdk/telemetry/client-reports/>),
so that Sentry's statistics show them. The counts travel with the next
envelope, later ones at most every 30 seconds, and on their own on
L</flush> and L</close> if no envelope took them along: as the
L<spec recommends|https://develop.sentry.dev/sdk/telemetry/client-reports/#sdk-recommendations>,
a short-lived process such as a CGI script sends no envelope of its own
for them. A report in an envelope Sentry rejected (also with C<429>) or
that failed on the way is sent again with the next one. At most 4 KiB go
in a report, as the spec of their envelope item says; what does not fit
follows with the next one. They are counted per DSN, shared by the
clients of a process that use the same DSN. Enabled by default; set to 0
to send none, which also stops counting.

=head3 shutdown_timeout

  Sentry::SDK->init({ shutdown_timeout => 5 });

The seconds the SDK waits at exit (and by default in L</flush> and
L</close>) for pending events to be sent, default 2. 0
does not wait; what is pending then is lost, with a warning.

=head3 transport_queue_size

The number of events waiting for the sender process, or held back during a
request without one (see L</SENDING>), default 100. Further events are
dropped and counted as C<queue_overflow>.
Logs travel 100 to an envelope; of them, fewer than 1000 wait in all
(buffered, held back, handed to the sender process or on their way in
the background of L<Mojo::IOLoop>), as
L<the log spec|https://develop.sentry.dev/sdk/telemetry/logs/#buffering>
demands, further ones are dropped as C<buffer_overflow>.

=head3 background_sender

  Sentry::SDK->init({ background_sender => 0 });

Whether a process serving many requests hands its events to a sender
process of its own instead of waiting for Sentry (see
L</SENDING>). Unset (the default), it does under PSGI servers
and FastCGI loops; 1 also under mod_perl, and in the daemons of Mojolicious
when their event loop cannot send. 0 sends every event in the process
that captured it.

=head3 server_name

The name of the host, sent with every event. Defaults to the
C<SENTRY_SERVER_NAME> environment variable, else the host name (e.g. to
name a container after its service instead of its random host name).

=head3 sample_rate

A number between 0 and 1: the share of error and message events that is
sent. Defaults to the C<SENTRY_SAMPLE_RATE> environment variable, else 1
(all). Spans are sampled with
L</traces_sample_rate>. As the
L<spec|https://develop.sentry.dev/sdk/foundations/client/#event-pipeline>
orders it, sampling comes last, after the event processors,
L</ignore_errors> and L</before_send>: an error they drop never counts for
the session (see L</RELEASE HEALTH>), one sampling drops does. Sampling
saves sending, not the work on the event before it.

=head3 in_app_include, in_app_exclude

  Sentry::SDK->init({
    in_app_include => ['My::Shared'],
    in_app_exclude => ['My::App::Vendored'],
  });

Stack trace frames are marked as application code (C<in_app>) if their file
lies below L</project_root> and not in a library directory (perl's own, CPAN,
local::lib or Carton's C<local/lib/perl5>). These options override that for
the given module name prefixes: C<My::Shared> matches C<My::Shared> and
C<My::Shared::Util>, but not C<My::SharedUtil>. C<in_app_include> takes
precedence. Frames of templates (whose module is the template's name, e.g.
C<shop/index.tt>) are application code wherever the template's file lies,
also outside of L</project_root> (e.g. a template directory apart from
the code), but in a library directory (templates shipped with a module).
These options override that, taking a template by its whole name only.

=head3 before_send

  Sentry::SDK->init({
    before_send => sub ($event, $hint) {

      # discard event we don't care about
      if (ref($hint->{original_exception}) eq 'My::Ignorable::Exception') {
        return undef;
      }

      # add a custom tag otherwise
      $event->{tags}{foo} = 'bar';

      return $event;
    },
  });

Called for error and message events immediately before they are sent, so
it's the final place where you can edit their data. Return the (modified)
event, or C<undef> to drop it. For exceptions,
C<< $hint->{original_exception} >> holds the captured exception as it was
thrown, also where the event reports what it wraps (see
L</capture_exception>: a L<Mojo::Exception> Mojolicious made of a string,
CGI::Application's message around a callback's exception);
L</ignore_errors> goes by what the event reports. The event is plain data
as Sentry's protocol defines it, stack traces included
(C<< $event->{exception}{values}[-1]{stacktrace}{frames} >>, each frame a
hash with C<filename>, C<lineno>, C<function>, C<vars> ...); so it is for
event processors of scopes.

=head3 before_send_span

  Sentry::SDK->init({
    before_send_span => sub ($span, $hint) {
      $span->{name} =~ s/\d+/N/g;
      delete $span->{attributes}{'db.query.text'};
      return $span;
    },
  });

Called for each span once it has ended, before it is buffered for
sending
(L<beforeSendSpan|https://develop.sentry.dev/sdk/telemetry/spans/#beforesendspan>). Gets a
copy of the span as sent (C<name>, C<trace_id>, C<span_id>,
C<parent_span_id>, C<is_segment>, C<status>, C<start_timestamp>,
C<end_timestamp>, C<links> and C<attributes>, a hash of plain values,
those the integrations collected scrubbed (see L</denylist>)); the hint is empty. Of the span
returned, the SDK takes C<name>, C<attributes> and C<status> (C<ok> or
C<error>); changes to other fields are ignored. It cannot drop a span: use L</ignore_spans>, which
decides before the span starts, or L</traces_sampler>. A callback that
dies or returns no hash leaves the span as it was, with a warning.
Event processors and L</before_send> do not get spans.

=head3 before_send_feedback

  Sentry::SDK->init({
    before_send_feedback => sub ($event, $hint) {
      delete $event->{contexts}{feedback}{contact_email};
      return $event;
    },
  });

Like L</before_send>, but for feedback (L</capture_feedback>), which
C<before_send> does not get.

=head3 before_send_log

  Sentry::SDK->init({
    before_send_log => sub ($log, $hint) {
      return undef if $log->{level} eq 'debug';
      $log->{attributes}{tenant} = My::App->tenant;
      return $log;
    },
  });

Called for each log (see L</LOGS>) before it is buffered for
sending: return the (modified) log, or C<undef> to drop it. The log has the
fields C<timestamp>, C<level> (C<trace>, C<debug>, C<info>, C<warn>,
C<error>, C<fatal>), C<severity_number>, C<body>, C<trace_id>, C<span_id>
(while a span is active) and C<attributes>, a hash of the values as
they were set, also those of the scopes (a value with its unit as a hash
of C<value> and C<unit>). Logs of the application are not scrubbed, those
of the logging integrations were when they were logged (see
L</denylist>). The hint is empty.

=head3 before_send_metric

Like L</before_send_log>, for metric values: they have the fields
C<timestamp>, C<type> (C<counter>, C<gauge>, C<distribution>), C<name>,
C<value>, C<unit> (if given), C<trace_id>, C<span_id> and C<attributes>.

=head3 ignore_errors

  Sentry::SDK->init({
    ignore_errors => ['My::NotFound', qr/^Client closed connection/],
  });

Exceptions to drop: a string is a class name, matching exceptions of that
class and its subclasses, or the full type the event reports (e.g.
C<HASH>, C<Error>, C<DBI::Error[40001]> or
C<DBIx::Class::Exception[40001]>); a regex is matched against the exception's
value (see L</capture_exception>) and its message as thrown, with the place
perl appends. Applied to the event as the event processors left it,
before L</before_send>.

=head3 ignore_spans

  Sentry::SDK->init({
    ignore_spans => [
      '/health',
      qr{^GET /static/},
      { name => qr/^SELECT/, attributes => { 'db.system.name' => 'sqlite' } },
    ],
  });

Spans not to record, decided when they start (see
L<ignoreSpans|https://develop.sentry.dev/sdk/telemetry/spans/#ignorespans>):
a string matches names containing it, a regex names it matches, and a
hash with C<name> and/or C<attributes> spans matching all of them. In
C<attributes>, strings and regexes match string values like names;
other values must be equal with the type they are sent with (C<42>
matches the number 42, not the string C<"42">), lists element by
element, strings in them exactly (C<< ['GET'] >> does not match
C<< ['GET /'] >>), without regexes. C<init> dies on patterns that would match no span or
every one: a regex in a list, C<undef>, a hash or an object as value, an
empty string. An ignored span is a L<Sentry::Tracing::NoopSpan>: an ignored
root span drops its whole unit of work and passes on a negative sampling
decision, so that the services it calls do not record the trace either;
an ignored child makes its children children of its parent. Each is counted as C<ignored> in the
client reports.

A request's root span renamed to its route once a framework knows it
(e.g. a Mojolicious route, or the route resolver of
L<Sentry::Integration::CGIApplication> under a server integration) is
matched again with its new name: if a pattern matches, it is dropped with
the spans it has so far, also counted as C<ignored>, and passes on a
negative sampling decision for the rest of the request. Spans already sent and requests
made before are beyond recall.

=head3 trace_ignore_status_codes

  Sentry::SDK->init({ trace_ignore_status_codes => [404, [301, 303]] });

HTTP status codes, and inclusive ranges of them as C<[from, to]>, of
requests whose spans are not sent (see
L<traceIgnoreStatusCodes|https://develop.sentry.dev/sdk/telemetry/traces/#traceignorestatuscodes>):
once the response status of a request served by a framework or server
integration is known, its root span and the spans waiting with it are
dropped, which the debug log tells and the client reports count as
C<event_processor>. Spans sent before, e.g. after
L</batch_flush_interval>, and the decision passed on to the services
called are beyond recall. Empty by default, as the spec requires for an
option introduced in a minor release; the spec recommends
C<[[301, 303], [305, 399], [401, 404]]> for most frameworks, which scanning
bots fill with requests of no use for debugging.

=head3 trace_health_checks

  Sentry::SDK->init({ trace_health_checks => 1 });

Whether root spans named like health checks are recorded; off by
default. The names are those Sentry's inbound filter for health checks
matches (where a project enables it), which dynamic sampling
deprioritizes as well (see
L<Deprioritize Health Checks|https://develop.sentry.dev/application-architecture/dynamic-sampling/biases/#deprioritize-health-checks>):
matched as a whole and ignoring case by the patterns C<*healthcheck*>,
C<*health-check*>, C<*heartbeat*>, C<*/health>, C<*/healthy>,
C<*/healthz>, C<*/health_check>, C<*/_health>, C<*/[_health]>,
C<*/live>, C<*/livez>, C<*/ready>, C<*/readyz>, C<*/ping>, C<*/up>
(each also with a trailing C</>), C<*/actuator/health> and
C<*/manage/health> (also with a path after them), e.g. C<GET /healthz> or
C<GET /api/ping/>. Such root spans are ignored like those of
L</ignore_spans>, as they start and when a request is renamed to its
route: nothing in them is recorded, they pass on a negative sampling
decision and count as C<ignored> in the client reports. Errors are
captured as in any other request. A request is matched by its path as
it starts, so that the services it calls are told: one a route names
otherwise is dropped as well (C<GET /sign/up>, even as C<GET
/sign/:step>).

=head3 trace_options_requests

  Sentry::SDK->init({ trace_options_requests => 1 });

Whether requests of method C<OPTIONS> (e.g. CORS preflight requests) get
a root span; off by default (see
L<traceOptionsRequests|https://develop.sentry.dev/sdk/telemetry/traces/#traceoptionsrequests>).
Without one, nothing in such a request is recorded or counted as
discarded; errors are captured as in any other request, and outgoing
requests pass on the caller's sampling decision, if any, else leave it to
the services they call.

=head3 template_span_min_duration_ms

  Sentry::SDK->init({ template_span_min_duration_ms => 5 });

Templates included by another (e.g. C<INCLUDE> of Template Toolkit,
C<include> of Mojolicious, or templates rendered by code a template calls)
whose span took no longer than this many milliseconds and has no children
are not sent: a list rendering a partial per row would make a span per row
that tells nothing. Templates that failed are always sent. Default 1; 0
sends them all. The client reports count the spans left out as
C<ignored>, as those of L</"ignore_spans">.

=head3 before_breadcrumb

  Sentry::SDK->init({
    before_breadcrumb => sub ($breadcrumb, $hint) {
      return undef if ($breadcrumb->{category} // '') eq 'query';
      return $breadcrumb;
    },
  });

Called for every breadcrumb before it is added to the scope, with the hint
given to L</add_breadcrumb>. Return the (modified) breadcrumb, or C<undef>
to drop it.

=head3 max_breadcrumbs

The number of breadcrumbs kept per scope and attached to an event (the
newest of all scopes in effect), default 100 or the value of the
C<SENTRY_MAX_BREADCRUMBS> environment variable. Breadcrumbs are attached to
errors and messages, not to spans.

=head3 max_value_length

Strings of the data in events are cut after this many characters, default
8192: breadcrumbs (e.g. SQL statements), request data (e.g. header
values), contexts, extra data, the user and the parameters of messages.
0 disables the limit. Attributes of spans, logs and metrics are cut after
100,000 characters instead (see L</TRACING>). Messages and exception
values are sent whole: Sentry limits them, and
L<the spec|https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/>
asks SDKs not to; only exception values beyond 65,536 characters are cut.
Tag values, also those of spans, are always sent as strings of at most
200 characters.

Text in events, logs and metrics may be Perl characters or bytes. Byte
strings (without Perl's UTF-8 flag, e.g. CGI parameters, values from DBI
or messages of C<die> in code without C<use utf8>) that are valid UTF-8 are
sent as UTF-8 text, others as Latin-1, hash keys included; limits count
characters. Rarely, Latin-1 text happens to be valid UTF-8 as well (e.g.
C<Ã©>) and is then shown decoded; decode such text in the application.

=head3 normalize_depth and normalize_max_breadth

Limits for the data of contexts, extra, user, request and breadcrumbs:
structures deeper than C<normalize_depth> levels (default 10) are replaced by
C<[Object]> or C<[Array]>, only the first C<normalize_max_breadth> (default
1000) keys or items are kept. Reference cycles are broken, objects are sent
as the result of their C<TO_JSON> method or as string. At most 100,000
values of this data are sent per event: references to the same data are
copied each time, which within these limits could still amount to
billions of values. Beyond that, structures are replaced as well.

=head3 attach_stacktrace

Messages (L</capture_message>, and events with a message but no stack
trace) get the stack trace of the place they were captured at, as
L<synthetic exception|https://develop.sentry.dev/sdk/telemetry/errors/#capturemessage>:
Sentry groups them by its frames and titles them by the function of the
top frame of the application. The message stays the event's message; the
synthetic exception is no error of the session, nor does
L</ignore_errors> apply to it. Disabled by default: Sentry groups messages
by their text then.

=head3 enable_logs

  Sentry::SDK->init({ enable_logs => ['Log4perl'] });

The logging integrations whose messages are sent as Sentry logs as well
(see L</LOGS>), by their name in C<Sentry::Integration::>: C<Log4perl>
(L<Log::Log4perl>) and C<MojoLog> (L<Mojo::Log>). Each sends from the
C<logs_level> of the integration on (default C<info>, see
L<Sentry::Integration::Logging/"logs_level">). None by default: logs count
against a quota of their own, and an application may log a lot. As the
L<spec|https://develop.sentry.dev/sdk/telemetry/logs/#spec-auto-emitted-logs>
asks, each integration is turned on by name, so that a logging
integration added in a later version sends nothing until it is named.
An application's own logging integration, built on
L<Sentry::Integration::Logging> and configured in L</integrations>, is
named by its class (C<< enable_logs => ['My::App::Logging'] >>). C<init>
dies on a true value instead of a list, and on names of no such
integration, naming the valid ones; a false value is the same as C<[]>. Logs sent with L</logger> do not need
it.

Defaults to the C<SENTRY_ENABLE_LOGS> environment variable, the names
separated by commas (C<SENTRY_ENABLE_LOGS=Log4perl,MojoLog>). So a
deployment can turn logs on per host or environment without changing the
application's code; the option given to C<init> takes precedence.

=head3 context_tags

  Sentry::SDK->init({ context_tags => ['request_id', 'tenant'] });

  Log::Log4perl::MDC->put(tenant => 'acme');

Keys of the logging context whose values become tags of errors and
messages (see
L<log context|https://develop.sentry.dev/sdk/foundations/client/configuration/#log-context>):
those of the L<Log::Log4perl::MDC>, over tags of the same name of the
scopes, also on events not logged through Log4perl. Values that are not
plain strings or numbers are left out. L<Mojo::Log> has no context of
named values (its C<context> is a list of strings), so it has none to
take.

=head3 batch_flush_interval

  Sentry::SDK->init({ batch_flush_interval => 1 });

The seconds after which a batch of logs or metrics is due (see L</LOGS>),
and the spans waiting for the end of their root span (see L</TRACING>),
default 5 as the
L<spec|https://develop.sentry.dev/sdk/foundations/processing/batch-processor/>
suggests: shorter gets them to Sentry sooner, longer sends fewer envelopes.
A number of seconds above 0, at most 30: longer would trouble Sentry in
grouping the spans of a trace
(L<spec|https://develop.sentry.dev/sdk/foundations/processing/batch-processor/>).
A due batch is sent with the next log or metric value, by the sender
process, at the end of a request where nothing else would send it, or
when an integration checks while the loop waits (see
L<Sentry::Integration::AnyEvent>, L<Mojolicious::Plugin::SentrySDK>); a
script that idles sends it at exit.

=head3 max_attachment_size

Attachments (L<Sentry::Attachment>) larger than this many bytes are not
sent, default 20 MiB.

=head3 capture_failed_requests

  Sentry::SDK->init({ capture_failed_requests => 0 });

Capture responses of outgoing HTTP requests with a status of
L</failed_request_status_codes> to a URL of L</failed_request_targets> as
errors, as
L<HTTP client errors|https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors>:
with the exception C<HTTPClientError> (C<HTTP Client Error with status
code: 503 from https://api.example.com>, with the stack of the call; of a
non-blocking request, whose response arrives in the event loop, the stack
where it was sent), the request (method, URL as spans record it, query) and the C<response>
context (status code, body size).

Server errors and throttling (5xx, 429), the backend's, group by server
(scheme, host in lower case, port unless the scheme's) and status code:
one issue per backend and status, rather than one per place calling it,
per retry or per path (names in paths, e.g. C</articles/news/>, would
make one per name). A 500 stays apart from the 502 of a deploy; the
events have the URLs. Other statuses (e.g. a 404 in
L</failed_request_status_codes>), mostly the caller's mistake with an
endpoint, group by method and path with ids as C<*>, too. The spec's
message gets what the issue groups, so that issues of different backends
do not look the same: C<... 502 from https://api.example.com>, C<... 404
for GET https://api.example.com/items/*>. The spec leaves grouping open;
a fingerprint set in L</before_send> wins.

A unit of work captures each such failure once, by the fingerprint the
SDK gives it (not one L</before_send> sets): retries and further calls
to the failing backend make no more events. They are breadcrumbs of its
later events, and count as C<event_processor> in the client reports.
Units of work are each request a web integration serves (CGI too) and
the blocks of L</with_isolation_scope>, L</continue_trace> and
L</new_trace>; threads of L<Coro> belong to the one they were created
in, so do timers and watchers set up in a request (e.g. a recurring one
of a long poll), for as long as they run. A block of
L</with_isolation_scope> in a request is a unit of work of its own.
L</before_send> and L</sample_rate> decide on the first alone: dropped,
the unit of work reports none of that failure, for a server error none
of that server and status. A unit of work that lasts (e.g.
L</with_isolation_scope> around the loop of a daemon) captures a failure
once for as long. Outside of units of work (a script, a daemon, a thread
of Coro created outside of them), every failure is captured.

Only responses of a server count: a request that got none (connection,
TLS, timeout) is a span with status C<error>, not an event, even if its
client makes up a status for it (LWP::UserAgent's 500 with
C<Client-Warning: Internal response>, HTTP::Tiny's 599, AnyEvent::HTTP's
59x).

Enabled by default, unlike the spec, which keeps it off for privacy
reasons until a major version: without L</send_default_pii>, the event
carries no headers of request and response (so no cookies) and no values
of the query, only its names (C<token=[Filtered]&page=[Filtered]>); tokens
in the path are C<*>, as in spans. With L</send_default_pii>, it has the
headers (without the trace headers; C<Authorization>, cookies and other
sensitive ones filtered) and the query (sensitive parameters filtered).
Bodies are never sent. Requests to relative URLs, the application's own
(e.g. those of L<Test::Mojo>), are not captured: their errors are the
application's own events.

L</before_send> gets the client's request and response in the hint, as
C<request> and C<response>: L<HTTP::Request> and L<HTTP::Response> of
L<LWP::UserAgent>, L<Mojo::Message::Request> and
L<Mojo::Message::Response> of L<Mojo::UserAgent>; for L<HTTP::Tiny> and
L<AnyEvent::HTTP>, which have no request objects, a hash of C<method>,
C<url> and C<headers>, and their response (HTTP::Tiny's hash, AnyEvent's
C<[$body, \%headers]>). A GraphQL request whose response has errors is
captured whatever its status (see L<Sentry::Integration::GraphQLClient>).

=head3 failed_request_status_codes

  Sentry::SDK->init({ failed_request_status_codes => [[500, 599], 429] });

The statuses of responses L</capture_failed_requests> captures: codes and
C<[min, max]> ranges of them. Default: C<[[500, 599]]>.

=head3 failed_request_targets

  Sentry::SDK->init({
    failed_request_targets => ['api.example.com', qr{^https://internal\.}],
  });

The URLs whose failed requests L</capture_failed_requests> captures,
matched like L</trace_propagation_targets>: a string matches URLs
containing it, a regex those it matches. The URL is matched as the
application requested it, before scrubbing. Default: all.

=head3 include_source_context

Stack trace frames carry the surrounding lines of source code. Enabled by
default. Only Perl files (C<.pm>, C<.pl>, C<.t>, C<.cgi>, C<.fcgi>,
C<.psgi>, C<.plx>, and files without extension starting with a C<perl>
shebang line) and templates (C<.ep>, C<.mt>, C<.tt>, C<.tt2>, C<.tmpl>,
C<.tx>) of up to 1 MB are read; file names in stack traces can be set by
code (C<#line>) and must not make the SDK send arbitrary files. Frames of
templates (see L<Sentry::Integration::TemplateToolkit>,
L<Sentry::Integration::HTMLTemplate>, L<Sentry::Integration::MojoTemplate>)
carry the lines of the file the template engine read, whatever its
extension, none for templates
without a file (text, a C<DATA> section) or a known line.
Hard-coded credentials are masked: string literals assigned to sensitive
names (C<< password => 'S3cret' >> becomes C<< password => '[Filtered]' >>,
also with C<=> and C<:> and in C<q()> and double quotes) and what
L<Sentry::DataScrubber/"text"> finds (URLs with user info, bearer tokens,
private keys); see L<Sentry::DataScrubber/"source_code"> for what it
misses. The masking takes the built-in names and L</denylist>, not
L</event_scrubber>. Set to 0 to send no source code to Sentry.

=head3 source_context_exclude

  Sentry::SDK->init({ source_context_exclude => ['conf', qr/Secrets/] });

Files whose source lines are never sent (nor taken into the fingerprint
of L</group_by_context_line>), e.g. configuration modules holding
credentials. A string is a path, relative ones relative to
L</project_root>: the file itself and every file below it as a directory
(C<conf> matches C<conf/Db.pm>, not C<conference.pm>). A regex is matched
against the absolute path of the file. Paths are compared as given,
else by their real paths, as files to L</project_root>. A single string or regex may be given for a
list of one. Their frames are sent without source lines, as
with L</include_source_context> off.

=head3 group_by_context_line

Sentry groups the stack traces of Perl by module (or file name) and
function of their frames, not by line or code: errors at different places
of one subroutine, or in different anonymous subroutines of a package
(route callbacks, L<Try::Tiny> blocks, promise and event loop callbacks),
end up in one issue. For Python, JavaScript (browser and Node), PHP and Ruby
it also takes the line of code of each frame. Enabled by default, the SDK
does the same for Perl: errors and messages with a stack trace get the
fingerprint C<['{{ default }}', ...]> with the source line of each frame
Sentry groups by (those of the application, if any), whitespace collapsed:
lines longer than 120 characters are left out, as are frames repeating the
one before. Stack trace rules of the Sentry project (C<-group>, C<+app>)
apply to the default grouping only, not to these lines. Without source lines
(L</include_source_context> off, files not readable) the event is left to
Sentry's grouping.

It is set after L</before_send>, from the frames it leaves: a fingerprint
of the application (set on the scope, the event or by C<before_send>) is
kept as it is, source lines C<before_send> removes stay out. Data scrubbing
rules of the Sentry server for source code don't reach the fingerprint; the
lines are those sent, hard-coded credentials masked (see
L</include_source_context>). Turn this off if the source code must not be
sent at all. Editing a line of a frame starts a new issue for its errors,
as Sentry's grouping by code does for Python, JavaScript, PHP and Ruby.

Set to 0 to leave grouping to Sentry, e.g. once your Sentry groups Perl by
line of code itself.

=head3 include_local_variables

Stack trace frames of exceptions carry the values of the lexical (C<my>)
variables in scope where the exception was thrown; in a named subroutine,
the lexicals of the file only if it uses them.
Enabled by default (with L<PadWalker>, a dependency of
the SDK). Set to 0 to send none.

Frames taken where an event is captured carry them as well: those of
messages with L</attach_stacktrace>, and those of an exception that was
never thrown where the die handler saw it (L</capture_exception> takes the
stack of its caller then). These frames are still live,
their values are taken right then, within the same limits.

Perl unwinds the frames before an exception can be captured, so the
values are taken when it is thrown, by the die handler (see
L<Sentry::Integration::DieHandler>), and copied right away, so that no
object lives longer because of it. That happens at every C<die>, also of
exceptions caught right away, which must be cheap:

=over

=item *

Every frame of application code (see
L</"in_app_include, in_app_exclude">), up to the innermost 50 of a deep
recursion; never those of libraries or the SDK.

=item *

Up to 10 variables per frame. Arrays and hashes are sent with their first
10 items or keys, and so are the structures in them, up to 3 levels deep,
while about 50 such nested values per frame last, shared among the
variables; further ones are sent as C<[Array]> or C<[Object]>. Strings and
keys are cut after 1024 characters. Objects are sent as their string, without
calling C<TO_JSON>: an object overloading C<""> as that string, others as
C<Class=HASH(0x...)>. No other overload is called (through C<fallback>,
stringifying a L<DBIx::Class::ResultSet> would count its rows in the
database). Tied variables and hashes a loop iterates over with C<each> are
not looked into.

=item *

About 100,000 characters of strings and keys per stack trace, so that
events stay small: further values are left out like those beyond the
first 10, and the frames further out carry none.

=item *

Variables are taken for up to 200 exceptions thrown per second and
process, also those caught right away; the frames of further exceptions
carry none, so that code throwing and catching in a loop stays cheap.
Events send variables of up to 50 stacks (exceptions or captured events)
per second and process; the frames of further ones carry none. Exceptions
the application catches do not count here. A rethrown exception keeps the
variables of its first throw.

=back

The values are scrubbed like the other data of the event (see
L</denylist>): C<$password> or the C<Authorization> key of C<%headers> are
sent as C<[Filtered]>.

=head3 integrations

  Sentry::SDK->init({
    integrations => [My::Integration->new],
  });

Adds custom integrations and configures the default ones: an instance of a
default integration class replaces the default instance. Load the class
first: the SDK loads the code of a default integration only once the
application loads a module it instruments.

  use Sentry::Integration::DBI;

  Sentry::SDK->init({
    integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
  });

Integrations instrument a module once it is loaded, regardless of whether it
is loaded before or after C<init>. They never load modules themselves. Their
constructors die on unknown arguments, so a misspelt one is noticed.

=head3 default_integrations

  Sentry::SDK->init({ default_integrations => 0 });

Set to a false value to skip the integrations that are enabled by default
(see L</INTEGRATIONS>), including the die handler that reports uncaught
exceptions. Custom L</integrations> are enabled nevertheless.

Integrations patch code process-wide and only once, but a patched call is
only recorded while the current client has the integration enabled. An
C<init> with other integration options therefore takes effect.

=head3 disabled_integrations

  Sentry::SDK->init({
    disabled_integrations => ['Sentry::Integration::Redis'],
  });

Integrations not to use, as class names or instances: e.g. one default
integration, keeping the others.
A class that is neither an integration of the SDK nor one of
L</integrations> (e.g. misspelt) is ignored with a warning.

=head3 transport

  Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });

The L<Sentry::Transport> that delivers the envelopes: an instance, or the
name of a class, which is loaded and created with C<from_options> by
C<init> (if that dies, C<init> warns and the SDK stays off). Defaults
to L<Sentry::Transport::Http>. With a transport given, the SDK captures
events also without L</dsn>, e.g. into L<Sentry::Transport::Memory>; tests of
an application use L<Sentry::Test>, which does that for every C<init>.

=head3 debug

Enables debug printing of all contexts to STDERR.

Debug printing can also be enabled with the C<SENTRY_DEBUG> environment
variable: C<SENTRY_DEBUG=1> (or another of the words of
L</send_default_pii>) enables all contexts, a comma separated list of
context names only the matching ones, C<*> works as wildcard
(e.g. C<SENTRY_DEBUG=Tracing,Sentry::Transport::*>). The C<debug> option
takes precedence: true enables all contexts, false none. Each C<init> sets
debug printing anew, a later one without the option back to
C<SENTRY_DEBUG>. Only the option makes C<init> die on unknown options.

=head2 add_breadcrumb

  Sentry::SDK->add_breadcrumb({
    category => "auth",
    message => "Authenticated user " . user->{email},
    level => Sentry::Severity::INFO,
  });

  Sentry::SDK->add_breadcrumb(\%breadcrumb, \%hint);

Adds the breadcrumb to the isolation scope. The optional hint is passed to
L</before_breadcrumb>.

You can manually add breadcrumbs whenever something interesting happens. For example, you might manually record a breadcrumb if the user authenticates or another state change happens.

=head2 add_feature_flag

  my $enabled = $flags->is_enabled('new-checkout');
  Sentry::SDK->add_feature_flag('new-checkout' => $enabled);

Records the result of a feature flag evaluation: call it wherever the
application evaluates a flag. Sentry shows the flags of an error in its
Feature Flags section and can tell which flags errors come with.

The result is recorded in the isolation scope, which keeps the 100 flags
evaluated last (see L<Sentry::FeatureFlags>); the errors and messages
captured in the request or job carry them as C<flags> context. The active
span, if any, gets the attribute C<flag.evaluation.new-checkout>, for the first 10 flags evaluated
in it (see L<Sentry::Tracing::Span/"set_flag">).

The result must be a boolean, as the
L<spec|https://develop.sentry.dev/sdk/foundations/client/integrations/feature-flags/#the-add_feature_flag-api>
demands: the result of a comparison (C<!!1>, C<< $variant eq 'b' >>), a
JSON boolean, C<\1> or C<\0>, or C<1> or C<0>. Other values, e.g.
C<'off'>, C<''> or C<undef>, are ignored with a warning, as Perl's truth
would make most of them true. Record flags of other types (variants,
numbers) as tags (L</"set_tag, set_tags">).

To forget the flags evaluated so far, e.g. of a job reusing its scope,
see L<Sentry::Scope/"clear_feature_flags">.

=head2 capture_exception

  eval {
    $app->run();
  };
  if ($@) {
    Sentry::SDK->capture_exception($@);
  }

You can pass an error object to capture_exception() to get it captured as event. It's possible to throw strings as errors.

Stack traces are taken from the exception if it carries one: Mojo::Exception,
Exception::Class, Throwable with StackTrace::Auto and others providing a
L<Devel::StackTrace> via C<trace> or C<stack_trace>. String exceptions get the
stack trace recorded by the die handler integration, others the one of the
C<capture_exception> call. Exceptions found via
C<cause>, C<previous> or C<previous_exception> are reported as chained
exceptions.

Sentry groups an exception by its type and stack frames, and titles the
issue with its type and value. The type is the class of an object (with
the type of a L<Template::Exception>, e.g. C<Template::Exception[file]>),
C<Error> for a string and the reference type (e.g. C<HASH>) for an
unblessed reference. The value is the message (of objects: their
C<message> method, else C<get_message>, else their stringification)
without what the frames
show and what differs per call: the place perl appends (C< at FILE line
N.>, also with C<< , <FH> line N >>, and without the dot as L<autodie>
appends it), on the last line only, C<...propagated>
lines and appended stack traces (L<Carp>'s C<confess>, L<Devel::StackTrace>).
An unblessed reference is dumped. A string exception a die handler
wrapped in an object (Mojolicious, in a L<Mojo::Exception>) is reported as
the string, and an exception a framework caught and died with in a message
of its own (CGI::Application's callbacks) as that exception. Errors DBI
raises get a type naming the SQLSTATE or the driver's error code (see
L<Sentry::Integration::DBI/"Error types">).

Exceptions nobody catches, which end the program, are captured
automatically (see L<Sentry::Integration::DieHandler>).

All C<capture_*> functions return the id of the event, or C<undef> if it
was not sent (no DSN, dropped by sampling, L</ignore_errors>,
L</before_send> or an event processor, or an error inside the SDK).

=head2 last_event_id

  my $event_id = Sentry::SDK->last_event_id;

The id of the last error or message event sent in the current isolation
scope (i.e. by this request; spans don't count), e.g. to show it to
the user. C<undef> if none was sent.

=head2 capture_message

  Sentry::SDK->capture_message('Payment provider slow');
  Sentry::SDK->capture_message('Payment provider slow', 'warning');
  Sentry::SDK->capture_message('Payment provider slow', \%capture_context);
  Sentry::SDK->capture_message('Payment provider slow', 'warning',
    \%capture_context);

  Sentry::SDK->capture_message('Cart %s has %d items', [$cart_id, $count]);
  Sentry::SDK->capture_message('Cart %s has %d items', [$cart_id, $count],
    'warning');
  Sentry::SDK->capture_message('Cart %s has %d items', [$cart_id, $count],
    \%capture_context);
  Sentry::SDK->capture_message('Cart %s has %d items', [$cart_id, $count],
    'warning', \%capture_context);

Captures a message (level C<info> unless given) and returns the event id,
C<undef> if nothing was sent. The capture context is the data of this event
only, as for L</capture_exception> (C<level>, C<tags>, C<extra>,
C<contexts>, C<user>, C<fingerprint>). Each argument after the message is
optional and told by its type, in this order: the parameters (a list), the
level (text), the capture context (a hash); a C<level> in the capture
context takes precedence over the level argument.

Sentry groups messages by their text, of which it ignores only numbers,
UUIDs and the like, not names, product codes or paths:
C<"Cart $cart_id is empty"> would open an issue for each cart id that is
not a number. Pass the variable parts as a list after a template with
C<sprintf> placeholders instead, the same way as for L</logger>: Sentry
then groups by the template, and the event shows the formatted text. The
event gets a
L<logentry|https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/>
with the template as C<message>, the parameters as C<params> and the text
as C<formatted>, which L</before_send> can change, e.g. to remove a
parameter; such an event has no C<message>. The parameters are data of
the event like C<extra>, limited by L</max_value_length> and the other
limits. Like the text of the message, they are sent as given, as the
spec demands for what the application sets
(L<user-set data|https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing>).

A list is always the parameters, the capture context is never one. A
template that does not match its parameters is sent formatted as well as
C<sprintf> can, without a warning; an empty list sends the template as
message without formatting it, so that C<%> needs no escaping there. The
template is code: put input of users into the parameters, never into the
template.

=head2 capture_event

  Sentry::SDK->capture_event(\%data);

Captures a manually created event and sends it to Sentry.

=head2 capture_feedback

  my $event_id = Sentry::SDK->capture_feedback({
    message             => 'The checkout button does nothing',
    name                => 'Jane Doe',
    contact_email       => 'jane@example.com',
    url                 => 'https://example.com/checkout',
    associated_event_id => Sentry::SDK->last_event_id,
  });

Sends L<feedback|https://develop.sentry.dev/sdk/telemetry/feedbacks/> of a
user, e.g. from a feedback form, which Sentry shows under User Feedback and
with the event of C<associated_event_id>. The fields are those of
L<the spec|https://develop.sentry.dev/sdk/telemetry/feedbacks/#capture-feedback>:
C<message> (required), C<contact_email>, C<name>, C<url>,
C<associated_event_id> and C<replay_id>; others are left out with a
warning.
Feedback gets the data of the scopes, their attachments, and those of the
optional hint:

  Sentry::SDK->capture_feedback({ message => $text },
    { attachments => [{ bytes => $screenshot, filename => 'screen.png' }] });

It is neither sampled nor passed to L</before_send>, but to
L</before_send_feedback>. Then it is validated as it would be sent, as
L<the spec|https://develop.sentry.dev/sdk/telemetry/feedbacks/#client-side-input-validation>
says: feedback without message, with a message of more than 4096
characters (which Sentry rejects) or with an C<associated_event_id> that
is no event id is dropped with a warning (client report reason
C<invalid>). Returns the event id, C<undef> if nothing was sent;
L</last_event_id> stays as it is.

=head2 logger

  Sentry::SDK->logger->info('Order %s placed', [$order_id],
    { 'order.items' => 3 });

The logger sending structured logs to Sentry, see L<Sentry::Logs> and
L</LOGS>.

=head2 metrics

  Sentry::SDK->metrics->count('order.placed');
  Sentry::SDK->metrics->distribution('order.value', $total,
    { unit => 'euro' });

Sends metrics to Sentry, see L<Sentry::Metrics> and L</METRICS>.

=head2 configure_scope

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_tag(foo => "bar");
    $scope->set_user({id => 1, email => "john.doe@example.com"});
  });

Passes the isolation scope to the callback, i.e. the data applies to
the whole request or job, not only to the innermost L</with_scope> block.
See L</SCOPES> and L<Sentry::Scope>.

=head2 set_tag, set_tags

  Sentry::SDK->set_tag(page_locale => 'de-at');
  Sentry::SDK->set_tags({ page_locale => 'de-at', tenant => 'acme' });

Sets tags on the isolation scope. Tags are indexed by Sentry and can be
searched and filtered by. They go with events only; spans, logs and
metrics get the scope's attributes instead (L</set_attributes>).

=head2 set_extra, set_extras

  Sentry::SDK->set_extra(order => { id => 42, items => 3 });
  Sentry::SDK->set_extras({ order => { id => 42 }, cart => [...] });

Sets additional data on the isolation scope. It is not indexed.

=head2 set_attributes

  Sentry::SDK->set_attributes({
    'app.tenant'     => 'acme',
    'app.cache.size' => { value => 512, unit => Sentry::Unit::KIBIBYTE },
  });

Sets attributes on the isolation scope, which the logs, metrics and spans
of the request or job get: see L<Sentry::Scope/"set_attribute, set_attributes, remove_attribute">
for values, removal and precedence. Events do not get them.

=head2 set_context

  Sentry::SDK->set_context(character => { name => 'Mighty Fighter', level => 19 });
  Sentry::SDK->set_context(character => undef);    # removes it

Sets (or, with C<undef>, removes) a named context on the isolation scope.

=head2 set_user

  Sentry::SDK->set_user({ id => 42, username => 'jane' });

Sets the user on the isolation scope. Mind your privacy obligations.

=head2 set_level

  Sentry::SDK->set_level(Sentry::Severity::WARNING);

Sets the level of all events captured in the isolation scope.

=head2 set_transaction_name

  Sentry::SDK->set_transaction_name('GET ' . ref $page);
  Sentry::SDK->set_transaction_name('checkout', 'view');

Renames the root span of the request (or job), with the source C<custom>
unless given (C<custom>, C<route>, C<url>, C<component>; see
L<Sentry::Tracing::Span/"name_source">), and gives errors captured in the
isolation scope the same name (their C<transaction>). The
framework integrations keep a C<custom> name, and a C<route> name over
their names after components (e.g. run modes) or URLs. Same as
C<< Sentry::SDK->get_isolation_scope->set_transaction_name >>, see
L<Sentry::Scope/"set_transaction_name">.

=head2 http_transaction_name

  Sentry::SDK->set_transaction_name(
    Sentry::SDK->http_transaction_name($query->request_method, '/articles/:id'),
    'route');

The name of an HTTP request as the web integrations make it:
the method, then the route, run mode or path given. Methods of RFC 9110
and C<PATCH> are named in upper case, others C<_OTHER> (so that clients
can't invent names), none C<GET>. For applications that route requests
themselves (see L<CGI::Application::Plugin::Sentry/Routes>).

=head2 with_scope

  Sentry::SDK->with_scope(sub ($scope) {
    $scope->set_tag(batch => $batch_id);
    Sentry::SDK->capture_message('batch failed');
  });

Runs the callback with a clone of the current scope as current
scope, so that changes don't outlive the callback. Returns the callback's
result and rethrows its exceptions.

Top-level functions such as L</"set_tag, set_tags"> write to the isolation scope, so
their data outlives the block; change the scope given to the callback
instead.

An active span started in the block forks the current scope (see
L</start_span>): until it ends, C<$scope> is no longer the current scope,
and data set on C<$scope> meanwhile does not reach the span's events. Set
it before starting the span, or on C<< Sentry::SDK->get_current_scope >>.

C<< $scope->clear_breadcrumbs >> on the given scope also hides the
breadcrumbs the global and isolation scope hold at that moment from events
captured in the block: the event gets no breadcrumb added before, but
those added afterwards to any scope.

=head2 with_isolation_scope

  Sentry::SDK->with_isolation_scope(sub ($scope) {
    Sentry::SDK->set_user({ id => $job->user_id });
    $job->run;
  });

Runs the callback with clones of the isolation and the current scope, e.g.
for a job of a worker process. The callback gets the isolation scope.
Returns the callback's result and rethrows its exceptions.

=head2 get_global_scope, get_isolation_scope, get_current_scope

  Sentry::SDK->get_isolation_scope->set_tag(tenant => 'acme');

The scopes in effect, see L</SCOPES> and L<Sentry::Scope>.

=head2 get_client

  my $client = Sentry::SDK->get_client;

The client of the current scope, else of the isolation scope, else of the
global scope, where L</init> puts it. Never C<undef>: before L</init> and
without DSN it is a L<Sentry::Client::NoOp>, which sends nothing. Its
options are readable with C<< Sentry::SDK->get_client->get_options >> (see
L<Sentry::Options>).

  return if !Sentry::SDK->get_client->is_active;

Whether the SDK is initialized and sends: the client is
L<active|https://develop.sentry.dev/sdk/foundations/client/#active-state>
from L</init> with a DSN or transport until it is closed.

=head2 get_current_span

  my $span = Sentry::SDK->get_current_span;
  $span->set_attribute('cache.hit' => !!1) if $span;

The active span of the current scope, else of the isolation or global
scope, if any: a L<Sentry::Tracing::Span>, or a
L<Sentry::Tracing::NoopSpan> while the trace is not sampled.

=head2 ignore_current_request

  sub cgiapp_prerun ($self, $run_mode) {
    Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
  }

Ignores the spans of the unit of work running now: of the request being
served, or in a script or job of the current run, i.e. the span started
without parent (see L</start_span>) with all its children. For decisions
taken after it started, which L</traces_sampler> and L</ignore_spans>
cannot know. Its spans wait in a buffer until it ends (see L</TRACING>):
those not sent yet are dropped, and so are the spans ending later;
children started later are not recorded. Each is counted as C<ignored> in
the client reports. Children sent already, after
L</batch_flush_interval> (5 seconds) or with 1000 spans or 1 MB waiting,
cannot be recalled: Sentry shows them without the span of the unit of
work. Until it ends, outgoing requests pass on a negative sampling
decision (C<sentry-trace> ending in C<-0>, baggage with
C<sentry-sampled=false>), also those of spans started before: the
services called do not record spans whose parent never arrives. Requests
made before have passed on the positive one, and those services' spans
show without their parent. Errors are still captured, with that negative
decision in their dynamic sampling context while the span runs. In a
forked child, only the child's spans are dropped
(see L</TRACING>). Does nothing while no span is recorded, or once the
span of the unit of work has ended.
See also L<Sentry::Tracing::Span/"ignore">.

=head2 start_span

  my $span = Sentry::SDK->start_span({
    name       => 'resize images',
    attributes => { 'sentry.op' => 'task', 'image.count' => scalar @images },
  });
  ...;
  $span->end;

  my $pdf = Sentry::SDK->start_span({ name => 'render invoice PDF' },
    sub ($span) { render_pdf($invoice) });

Starts a span, see
L<starting spans|https://develop.sentry.dev/sdk/telemetry/spans/#starting-spans>.
Takes a hash reference of options and, optionally, a block (see
L</"With a block">):

=over

=item name

The name of the span.

=item attributes

A hash of attributes: strings, numbers, booleans or lists of them (see
L<Sentry::Tracing::Span/"set_attribute">). C<sentry.op> is the operation,
C<sentry.segment.name.source> the source of a root span's name (default
C<custom>).

=item parent_span

The parent span. Default: the active span (see L</get_current_span>);
without one, the span is a root span. C<undef> starts a root span even
while a span is active.

=item active

Whether the span becomes the active span until it ends, so that spans
started meanwhile are its children. Default true. An active span forks
the current scope: the fork holds the span and is in effect in its place
until the span ends, so that data set on the current scope meanwhile
belongs to the span (see L</SCOPES>). Ending it puts the scope before in
effect again, with the span that was active before, unless another span
or a block (e.g. of L</with_scope>) is in effect by then; callbacks bound
meanwhile (see L<Sentry::Scope/"bind_scopes">) keep the fork and get the
span active before it. A span ending inside a block (e.g. of
L</with_scope>) cannot put the scope before back: when the block ends, the
fork is in effect again, without span, until the block around it ends.

=item links

Links to spans of other traces, see L<Sentry::Tracing::Span/"add_link">.

=back

A root span joins the trace the isolation scope continues (see
L</continue_trace>), else it starts a trace; it is sampled then (see
L</traces_sample_rate>). Returns a L<Sentry::Tracing::Span>, or a
L<Sentry::Tracing::NoopSpan> if it is not sampled, ignored (see
L</ignore_spans>) or tracing is disabled. End it with
C<< $span->end >>; it is sent then (see L</TRACING>). A span that is never
ended is not sent.

Always end a root span you start, also when the code dies (e.g. in a
guard or C<finally>, or with a block): an active root span and the scopes
it started in hold each other, so one never ended stays in memory with its
scopes. Child spans hold their scope weakly; the root spans of requests are
ended by the framework integrations.

=head3 With a block

Given a block, C<start_span> calls C<< $code->($span) >> with the new span,
the active span while it runs (unless C<< active => 0 >>), and ends the span
when the block is left: when it returns, dies, or loop control or C<exit>
leaves it. It returns what the block returns, in the context
C<start_span> is called in. If the block dies, the span gets status
C<error> unless the block set one, and the exception passes unchanged: it is
not caught and rethrown, so C<$SIG{__DIE__}> runs once per C<die>, and C<$@>
is what it would be without the span. C<$!> and C<$?> are what the block
left. Afterwards the span active before is active again (see
L<setting spans on scope|https://develop.sentry.dev/sdk/telemetry/spans/#spec-span-on-scope>).
The block runs also if the span is not recorded (it gets a
L<Sentry::Tracing::NoopSpan>), and while the SDK is not initialized.

=head2 new_trace

  Sentry::SDK->new_trace(sub ($scope) {
    Sentry::SDK->start_span({ name => 'nightly cleanup' }, sub ($span) {
      ...;
    });
  });

Runs the callback in a new isolation scope (see L</with_isolation_scope>)
with a trace of its own and no active span, e.g. for each job of a worker
that should not belong to the trace of the code around it. Returns the
callback's result and rethrows its exceptions.

=head2 continue_trace

  my $result = Sentry::SDK->continue_trace(
    { 'sentry-trace' => $message->{sentry_trace}, baggage => $message->{baggage} },
    sub ($scope) {
      Sentry::SDK->start_span({
        name       => 'process message',
        attributes => { 'sentry.op' => 'queue.process' },
      }, sub ($span) {
        ...;
      });
    }
  );

Runs the callback in a new isolation scope (see L</with_isolation_scope>)
that continues the trace of the given C<sentry-trace> and C<baggage>
header values. Header names are case-insensitive; CGI variable names
(C<HTTP_SENTRY_TRACE>) work as well, so C<\%ENV> of a CGI request will do.
Without valid C<sentry-trace> the callback runs in a new trace.
Root spans started in the callback join the trace: the caller's span is
their parent and its sampling decision theirs. Errors
captured in the callback belong to the trace, too. Returns the callback's
result and rethrows its exceptions.

Requests of the framework integrations do this on their own.

=head2 get_traceparent, get_baggage

  my $sentry_trace = Sentry::SDK->get_traceparent;
  my $baggage      = Sentry::SDK->get_baggage;

The values of the C<sentry-trace> and C<baggage> headers that continue the
current trace: of the active span while tracing is enabled, else of the
trace of the isolation scope. For custom clients and messages, or the
meta tags of a browser SDK (C<< <meta name="sentry-trace"> >> and
C<< <meta name="baggage"> >>). C<undef> without client.

=head2 flush

  my $all_sent = Sentry::SDK->flush($timeout);

Sends what is pending within C<$timeout> seconds (default:
L</shutdown_timeout>): the logs, metrics and spans the client buffers, the
events held back during a request, the client reports, and the events sent
in the background, by the sender process or by L<Mojo::IOLoop>. It takes
no longer than C<$timeout>, as the
L<spec|https://develop.sentry.dev/sdk/foundations/client/#client-lifecycle>
demands: what it leaves no time for waits for the next flush, or the exit.
Returns whether all of them were sent (or dropped, e.g. by rate limits,
which client reports count). This happens automatically when the process
exits normally.

C<flush> runs the event loop to wait for background requests, i.e. other
events of the loop are processed meanwhile; at exit, callbacks of timers
and requests of the application no longer run (see
L<Sentry::Integration::MojoIOLoop>). It can't wait while the loop is
running (inside a callback) and returns false immediately if events are
pending then. A forked child does not wait for events of its parent. Events
are sent in the background only once the loop has iterated in the current
process (or the Mojolicious plugin dispatches a request), so that a child
forked inside a running loop, which inherits its "running" state, does not
lose them.

=head2 close

  Sentry::SDK->close($timeout);

Like L</flush>, but disables the client afterwards: nothing is captured
anymore until the next L</init>.

=head2 capture_check_in

  my $check_in_id = Sentry::SDK->capture_check_in(
    { monitor_slug => 'nightly-report', status => 'in_progress' },
    \%monitor_config,
  );
  ...;
  Sentry::SDK->capture_check_in({
    monitor_slug => 'nightly-report',
    check_in_id  => $check_in_id,
    status       => 'ok',           # or 'error'
    duration     => $seconds,
  });

Sends a check-in (see L</"CRON MONITORING">) and returns its id (a new
one unless given), or C<undef> if it was not sent, e.g. without DSN. The
optional monitor configuration, best sent with C<in_progress> only, has
the keys of
L<monitor_config|https://develop.sentry.dev/sdk/telemetry/check-ins/#monitor-configuration-payload>:
C<schedule> (required: C<< { type => 'crontab', value => '0 2 * * *' } >>
or C<< { type => 'interval', value => 2, unit => 'hour' } >>, units
C<year>, C<month>, C<week>, C<day>, C<hour>, C<minute>), C<checkin_margin>
and C<max_runtime> (minutes), C<failure_issue_threshold> and
C<recovery_threshold> (check-ins), C<timezone> (e.g. C<Europe/Berlin>)
and C<owner> (e.g. C<team:backend>). The interval, C<checkin_margin>,
C<max_runtime> and the thresholds are positive numbers, fractions are
rounded up to the whole numbers Sentry takes.

Mistakes are reported, naming the caller, also without DSN, but do not
die. An invalid check-in is not sent. A mistake in the monitor
configuration costs only the mistaken key, or the whole configuration
without valid schedule: the check-in is sent anyway, so that Sentry does
not report the job as missed. C<trace_id> is set by the SDK.

=head2 monitor

  my $result = Sentry::SDK->monitor($monitor_slug, sub { ... }, \%monitor_config);

Checks in C<in_progress> (with the optional monitor configuration, see
L</capture_check_in>), runs the code, then checks in C<ok>, or C<error> if
the code died or exited with an error status, with the duration. Invalid
arguments only cost the check-ins (with a warning, see
L</capture_check_in>): the code runs anyway. Returns what the code returns
(in the context of the call); what it dies with passes unchanged, without
being caught.

=head2 start_session, end_session

  Sentry::SDK->end_session;      # e.g. before a long idle phase
  Sentry::SDK->start_session;

End the session of the program (as C<exited>, or as C<unhandled> after an
unhandled error; one that crashed has ended already) and start a new one,
ending the current one first. For long running programs whose work comes in
phases, see L</"RELEASE HEALTH">; L</init> starts the first one.

=head1 PUBLIC API

What applications may use, and what changes incompatibly only with a new
major version, is what the documentation of these modules describes:

=over

=item *

this module, L<Sentry::SDK::Auto> and the plugins
L<Mojolicious::Plugin::SentrySDK>, L<CGI::Application::Plugin::Sentry> and
L<Plack::Middleware::SentrySDK>;

=item *

the classes applications get from the SDK or hand to it:
L<Sentry::Scope>, L<Sentry::Scope::Context>, L<Sentry::Tracing::Span>,
L<Sentry::Tracing::NoopSpan>, L<Sentry::Client>, L<Sentry::Client::NoOp>,
L<Sentry::Options>, L<Sentry::DataScrubber>, L<Sentry::Attachment>,
L<Sentry::LogEntry>, L<Sentry::FeatureFlags>, L<Sentry::Logs>,
L<Sentry::Metrics>, L<Sentry::Severity>, L<Sentry::Unit>, L<Sentry::Env>,
L<Sentry::DSN>, L<Sentry::Result>, L<Sentry::Envelope>,
L<Sentry::Envelope::Item> and the
transports L<Sentry::Transport>, L<Sentry::Transport::Http> and
L<Sentry::Transport::Memory>;

=item *

the integrations (C<Sentry::Integration::*>, see L</INTEGRATIONS>) and
what custom integrations are built with: L<Sentry::Integration::Base>,
L<Sentry::Integration::Logging>, L<Sentry::Instrumentation> and the
modules under it (C<Sentry::Instrumentation::*>);

=item *

L<Sentry::Test>, L<Sentry::Test::Clock>, L<Sentry::Test::Ids> and
L<Sentry::Test::Server>, for the tests of applications;

=item *

the options of L</init> and the environment variables they document.

=back

Everything under C<Sentry::Internal::> is internal: it may change in any
release, and PAUSE does not index it. Methods and functions whose names
start with an underscore are internal wherever they are.

=head1 AUTHOR

Philipp Busse E<lt>pmb@heise.deE<gt>

=head1 COPYRIGHT

Copyright 2021- Philipp Busse

=head1 LICENSE

This library is free software; you can redistribute it and/or modify
it under the same terms as Perl itself.

=head1 SEE ALSO

L<Sentry::SDK::Manual>,
L<Sentry's documentation|https://docs.sentry.io>,
L<Sentry's SDK development guide|https://develop.sentry.dev/sdk/>.

=cut
