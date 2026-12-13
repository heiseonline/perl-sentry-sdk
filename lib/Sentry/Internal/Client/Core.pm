package Sentry::Internal::Client::Core;
use Sentry::Internal::Base -base;

use Sentry::DataScrubber                             ();
use Sentry::Internal::Client::Scheduler              ();
use Sentry::Internal::Client::Cores                  ();
use Sentry::Internal::Client::Hooks                  ();
use Sentry::Internal::Client::EventPipeline          ();
use Sentry::Internal::Client::EventPipeline::Capture ();
use Sentry::Internal::Client::ExceptionEvent         ();
use Sentry::Internal::Client::Integrations           ();
use Sentry::Internal::Event::Feedback                ();
use Sentry::Internal::ReleaseHealth                  ();
use Sentry::Internal::Client::Sender                 ();
use Sentry::Internal::Client::Spans                  ();
use Sentry::Internal::Telemetry                      ();
use Sentry::Internal::Client::Backpressure           ();
use List::Util                                       qw(max);
use Scalar::Util                                     qw(blessed weaken);
use Sentry::Internal::Deadline                       ();
use Sentry::Internal::Tracing::PropagationTargets    ();
use Sentry::Instrumentation::Patcher                 ();
use Sentry::Internal::Runtime                        ();
use Sentry::Internal::Logger                         qw(logger);
use Sentry::Severity                                 ();
use Sentry::Options                                  ();
use Sentry::Internal::Stacktrace                     ();
use Sentry::Internal::Stacktrace::LocalVariables     ();
use Sentry::Internal::Stacktrace::Origin             ();
use Sentry::Internal::ReportedExceptions             ();
use Sentry::Internal::Try                            qw(try_catch);
use Sentry::Internal::Type                           qw(instance_of);

sub _dsn ($self) { $self->_options->parsed_dsn }

# The public Sentry::Client of this core, held weakly: it holds the core.
# The integrations' hooks get it.
has client => (required => 1);

# Given to new: what the client derives from them is built once
has _options => (required => 1, isa => instance_of('Sentry::Options'));
has transport => (
  is      => 'lazy',
  default => sub ($self) {
    my $options = $self->_options;
    return blessed $options->transport
      ? $options->transport
      : $options->transport_class->from_options($options);
  }
);
has _closed => (is => 'rw', default => !!0);

# Read-only: defaults are added once their module is loaded, see
# Sentry::Internal::Client::Integrations
has integrations => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Client::Integrations->from_options($self->_options);
  }
);

# What is sent in batches and how logs, metrics and sessions get there is
# kept apart from the events. The parts get what they use, not the client. The
# sdk metadata, set by init, is the sender's for envelopes, events and logs
# alike.
has _sender => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Client::Sender->new(
      transport => $self->transport,
      dsn       => $self->_dsn,
      sdk       => $self->_options->sdk_metadata,
    );
  }
);
has scheduler => (
  is      => 'lazy',
  default => sub ($self) {

    # The core holds the buffers: weakly back
    weaken(my $core = $self);
    return Sentry::Internal::Client::Scheduler->new(
      sender               => $self->_sender,
      batch_flush_interval => $self->_options->batch_flush_interval,
      sampling_context_of  => sub ($root) {
        return $core && $root->dynamic_sampling_context($core);
      },
    );
  }
);
has _telemetry => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Telemetry->new(
      options   => $self->_options,
      sender    => $self->_sender,
      scheduler => $self->scheduler,
    );
  }
);
has _spans => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Client::Spans->new(
      options      => $self->_options,
      sender       => $self->_sender,
      scheduler    => $self->scheduler,
      integrations => $self->integrations,
    );
  }
);
has _release_health => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::ReleaseHealth->new(
      options   => $self->_options,
      scheduler => $self->scheduler,
    );
  }
);

# Its lifecycle hooks, see Sentry::Internal::Client::Hooks
has hooks =>
  (is => 'lazy', default => sub { Sentry::Internal::Client::Hooks->new });

# The way of errors, messages and feedback, see
# Sentry::Internal::Client::EventPipeline
has _event_pipeline => (
  is      => 'lazy',
  default => sub ($self) {
    Sentry::Internal::Client::EventPipeline->new(
      options        => $self->_options,
      sender         => $self->_sender,
      release_health => $self->_release_health,
      integrations   => $self->integrations,
    );
  }
);

# client: the Sentry::Client it serves. options: those of init, or a
# Sentry::Options. integrations: those of the options by default.
sub new ($class, %args) {
  my $options = delete $args{options} // {};
  delete $args{integrations} if !defined $args{integrations};
  my $self = $class->SUPER::new(%args,
    _options => blessed $options && $options->isa('Sentry::Options')
    ? $options
    : Sentry::Options->new($options));
  weaken $self->{client};
  $self->_warn_about_plain_http;

  # A transport that cannot be created fails here, not with every event.
  # Building it opens nothing: connections and the sender process are
  # made on the first envelope, after a server forked its workers.
  try_catch(sub { $self->transport },
    sub ($error) { die "its transport could not be created: $error" });
  $self->_hook_parts;
  Sentry::Internal::Client::Cores->register($self->client, $self);
  return $self;
}

# Its parts act at its flush and close as other hooks do. Weakly: the core
# holds its hooks.
sub _hook_parts ($self) {
  weaken(my $core = $self);
  $self->hooks->on(Sentry::Internal::Client::Hooks::FLUSH,
    'Sentry::Internal::Client::Scheduler' =>
      sub { $core->scheduler->send_all })->on(
      Sentry::Internal::Client::Hooks::CLOSE,
      'Sentry::Internal::ReleaseHealth' => sub { $core->_release_health->close }
      );
  return;
}

# Events carry request data, stack traces and source code
sub _warn_about_plain_http ($self) {
  my $dsn = $self->_dsn or return;
  return if $dsn->protocol ne 'http' || $dsn->is_on_private_network;

  logger->warn('The DSN uses http: events are sent unencrypted');
  return;
}

sub is_active ($self) {
  return !$self->_closed;
}

# Built by new, as the origin (which scans @INC for library directories):
# at init, before a server forks its workers, not in each worker's first
# request
has _propagation_targets => (
  default => sub ($self) {
    Sentry::Internal::Tracing::PropagationTargets->new(
      targets => $self->_options->trace_propagation_targets);
  }
);

sub should_propagate_trace ($self, $url) {
  return $self->_propagation_targets->matches($url);
}

sub is_sentry_url ($self, $url) {
  my $dsn = $self->_dsn or return !!0;
  return $dsn->is_endpoint($url);
}

# The organization traces may be continued from, see
# https://develop.sentry.dev/sdk/foundations/trace-propagation/
sub org_id ($self) {
  return $self->_options->org_id // ($self->_dsn && $self->_dsn->org_id);
}

sub is_tracing_enabled ($self) {
  return $self->_options->is_tracing_enabled;
}

# Backpressure handling, see Sentry::Internal::Client::Backpressure
has _backpressure => (
  is      => 'lazy',
  default => sub ($self) {
    return undef if !$self->_options->enable_backpressure_handling;
    return Sentry::Internal::Client::Backpressure->new(
      transport => $self->transport);
  }
);

# Root spans are sampled with their rate divided by 2 to the power of it
sub downsample_factor ($self) {
  return 0 if !$self->is_tracing_enabled;
  my $backpressure = $self->_backpressure or return 0;
  return $backpressure->downsample_factor;
}

# The dynamic sampling context of a trace this SDK is the head of: what
# the client knows, and the given values of the trace. As strings, which
# is what baggage and the envelope header carry.
# https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/
sub dynamic_sampling_context ($self, %trace) {
  my $options = $self->_options;
  my %context = (
    public_key  => $self->_dsn && $self->_dsn->user,
    org_id      => $self->org_id,
    release     => $options->release,
    environment => $options->environment,
    %trace,
  );
  return { map { defined $context{$_} ? ($_ => "$context{$_}") : () }
      keys %context };
}

# See Sentry::Internal::Initializer: created before the client is in
# effect, set up once it is
sub prepare_integrations ($self) {
  $self->integrations->prepare;
  return;
}

sub setup_integrations ($self) {
  $self->integrations->setup($self->client);
  return;
}

# Modules the application loaded past the integrations' @INC hook (e.g.
# from a directory put in front of it after init) are patched now, so that
# the span tree gets their spans. The client, not the scope: it sets up the
# integrations.
sub before_start_root_span ($self) {
  Sentry::Instrumentation::Patcher::run_pending();
  return;
}

# The instance of the given integration class this client uses, if any.
# Called on every instrumented call.
sub get_integration ($self, $class) {
  return $self->integrations->get($class);
}

# Callers pass undef for the default level, too. $message is text or a
# Sentry::LogEntry.
sub event_from_message ($self, $message, $level = undef, $hint = undef) {
  my %event = (
    event_id => $hint && $hint->{event_id},
    level    => $level // Sentry::Severity::INFO,
    blessed $message && $message->isa('Sentry::LogEntry')
    ? (logentry => $message->to_payload)
    : (message => defined $message && !ref $message ? "$message" : $message),
  );

  return \%event;
}

sub capture_message (
  $self, $message,
  $level = undef,
  $hint  = undef,
  $scope = undef
) {
  my $event = $self->event_from_message($message, $level, $hint);

  return $self->_capture_event($event, $hint, $scope, message => 1);
}

sub capture_event ($self, $event, $hint = undef, $scope = undef) {
  return $self->_capture_event($event, $hint, $scope);
}

# The exception and its causes, see Sentry::Internal::Client::ExceptionEvent
sub event_from_exception ($self, $exception, $hint = undef, $scope = undef) {
  return Sentry::Internal::Client::ExceptionEvent->new(core => $self)
    ->event($exception, $hint);
}

# The frames are live: their variables are taken here
sub current_stacktrace ($self) {
  my $stacktrace
    = Sentry::Internal::Stacktrace->from_caller($self->stacktrace_options);
  my $local_variables = $self->local_variables;
  $stacktrace->local_variables(
    $local_variables->capture_from_caller($stacktrace->caller_frames))
    if $local_variables;
  return $stacktrace;
}

sub stacktrace_options ($self) {
  my $options = $self->_options;
  return (
    origin                 => $self->_origin,
    include_source_context => $options->include_source_context,
    source_context_exclude => $options->source_context_exclude // [],
    source_scrubber        => Sentry::DataScrubber->of_options($options),
  );
}

# For every stack trace the client takes, and its local variables
has _origin => (
  default => sub ($self) {
    my $options = $self->_options;
    return Sentry::Internal::Stacktrace::Origin->new(
      map { ($_ => $options->$_) }
      grep { $options->$_ } qw(in_app_include in_app_exclude project_root));
  }
);

# Takes the variables of the frames of thrown exceptions, if enabled. Kept:
# the die handler asks at every die, events count what they send.
has local_variables => (
  is      => 'lazy',
  default => sub ($self) {
    return undef if !$self->_options->include_local_variables;
    return Sentry::Internal::Stacktrace::LocalVariables->new(
      origin => $self->_origin);
  }
);

# Rethrown, the exception may end the program: it is reported once. In the
# isolation scope in effect: $scope is the merged data of the scopes.
sub capture_exception ($self, $exception, $hint = undef, $scope = undef) {
  Sentry::Internal::ReportedExceptions->mark($exception,
    Sentry::Scope->get_isolation_scope);
  $hint = { original_exception => $exception, ($hint // {})->%* };
  my $event = $self->event_from_exception($exception, $hint);

  return $self->_capture_event($event, $hint, $scope);
}

# Returns the event id, or undef if the feedback was not sent
sub capture_feedback ($self, $feedback, $hint = undef, $scope = undef) {
  return $self->_capture_event(
    Sentry::Internal::Event::Feedback->from_feedback($feedback),
    $hint, $scope);
}

# Logs and metrics, see Sentry::Internal::Telemetry
sub capture_log ($self, $log, $scope = undef) {
  return if $self->_closed;
  $self->_telemetry->capture_log($log, $scope);
  return;
}

sub capture_metric ($self, $metric, $scope = undef) {
  return if $self->_closed;
  $self->_telemetry->capture_metric($metric, $scope);
  return;
}

# A span that ended, see Sentry::Internal::Client::Spans. $scope: the data of the
# scopes it is sent with. A closed client takes no more spans.
sub capture_span ($self, $span, $scope = Sentry::Scope->new) {
  return if $self->_closed;
  $self->_spans->capture($span, $scope, $self->client);
  return;
}

# See Sentry::Tracing::Span/ignore
sub drop_buffered_spans_of ($self, $root) {
  $self->_spans->drop_buffered($root);
  return;
}

# Sends what must not wait for the next request, e.g. when a request has
# ended: the logs and metrics collected. Only the named buffers if any.
sub send_buffered ($self, @names) {
  $self->scheduler->send_buffered(@names);
  return;
}

# A request (or another unit of work) ended, see
# Sentry::Internal::Client::Scheduler
sub unit_of_work_ended ($self) {
  $self->scheduler->unit_of_work_ended;
  return;
}

# Seconds until a loop waiting for requests checks again what is due, at
# most $max
sub due_check_interval ($self, $max) {
  return $self->scheduler->check_interval($max);
}

# Cheap enough for every pass of a loop: a process serving no requests,
# such as the manager of a preforking server, sends its logs, metrics and
# sessions here instead of at exit, and a daemon gets a new session each
# day. Returns whether anything was sent.
sub send_due ($self) {
  $self->_release_health->renew_application_session;
  return $self->scheduler->send_due;
}

# Closes the connection the transport keeps open, e.g. before a server
# forks its workers: each would keep a copy of it
sub disconnect ($self) {
  $self->transport->disconnect;
  return;
}

# Returns the event id, or undef if the event was not sent. $event: a
# Sentry::Internal::Event or its data. %how: message (captured by capture_message).
sub _capture_event ($self, $event, $hint = undef, $scope = undef, %how) {
  return undef if $self->_closed;

  my $sent = $self->_event_pipeline->run(
    $event,
    Sentry::Internal::Client::EventPipeline::Capture->new(
      core       => $self,
      hint       => { ($hint // {})->%* },
      scope      => $scope,
      is_message => !!$how{message},
    )
  );
  return $sent && $sent->event_id;
}

# For the client reports: what the SDK dropped instead of sending, e.g.
# record_lost_event(sample_rate => 'span')
sub record_lost_event ($self, $reason, $category, $quantity = 1) {
  $self->_sender->record_lost_event($reason, $category, $quantity);
  return;
}

# Sends what is pending within $timeout seconds (default: the option
# shutdown_timeout). Returns whether all was sent. See Sentry::SDK->flush.
# Spec: foundations/client/#shutdown
# Spec: foundations/client/#client-lifecycle, at most $timeout seconds in
# all, also for the buffered logs, metrics and spans
# The application may call it while handling an error: what sends (e.g.
# HTTP::Tiny, Mojo::IOLoop) catches its failures with eval
sub flush ($self, $timeout = undef) {
  local $@ = $@;
  $timeout = max 0, $timeout // $self->_options->shutdown_timeout;
  my $deadline  = Sentry::Internal::Deadline->after($timeout);
  my $transport = $self->transport;
  $transport->sending_by($timeout,
    sub { $self->hooks->emit(Sentry::Internal::Client::Hooks::FLUSH) });
  return $transport->flush($deadline->remaining);
}

# Like flush, but the client captures nothing afterwards: the session of
# the program ends
sub close ($self, $timeout = undef) {
  local $@ = $@;
  $self->end_application_session;
  my $flushed = $self->flush($timeout);
  $self->_closed(!!1);
  $self->hooks->emit(Sentry::Internal::Client::Hooks::CLOSE);
  return $flushed;
}

# Release health, see Sentry::Internal::ReleaseHealth
sub start_session ($self, $scope, @mode) {
  return $self->_release_health->start_session($scope, @mode);
}

# The session of the program, see Sentry::SDK->start_session. A web
# application has none: it would replace the session of the request.
sub start_application_session ($self, $scope) {
  return logger->log('A web application has no session of its own')
    if Sentry::Internal::Runtime->is_web_application;
  $self->start_session($scope);
  return;
}

# $previous: the core of the client before, see Sentry::SDK->init
sub continue_application_session ($self, $scope, $previous) {
  return $self->_release_health->continue_application_session($scope,
    $previous->isa(__PACKAGE__) ? $previous->_release_health : undef);
}

sub end_session ($self, $session, $status = undef) {
  $self->_release_health->end_session($session, $status);
  return;
}

# Ends the session of the program, see Sentry::SDK->end_session
sub end_application_session ($self, $status = undef) {
  $self->_release_health->end_application_session($status);
  return;
}

sub capture_session ($self, $session) {
  $self->_release_health->capture_session($session);
  return;
}

# Returns the id of the check-in (a Sentry::Internal::CheckIn), or undef if it was
# not sent. Check-ins pass no hooks: before_send is for errors (see
# https://develop.sentry.dev/sdk/telemetry/check-ins/). The dynamic
# sampling context of its trace becomes the trace header, see
# https://develop.sentry.dev/sdk/foundations/trace-propagation/#default-propagation-no-tracing-config
sub capture_check_in ($self, $check_in, $dynamic_sampling_context = undef) {
  return undef if $self->_closed;
  my $options = $self->_options;
  $self->_sender->send_items_in_trace(
    $dynamic_sampling_context,
    $check_in->to_envelope_item(
      release     => $options->release,
      environment => $options->environment,
    )
  );
  return $check_in->check_in_id;
}

sub get_options ($self) {
  return $self->_options;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Core - Internal: what a client does

=head1 SYNOPSIS

  my $core = Sentry::Internal::Client::Cores->of($client);
  $core->record_lost_event($reason, Sentry::Internal::DataCategory::SPAN);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
state and the work of a L<Sentry::Client>, which has the public methods
only and calls those of its core. Created by C<< Sentry::Client->new >>
(C<client>, C<options>, optionally C<integrations> and C<transport>),
which dies if the transport cannot be created; registered with
C<Sentry::Internal::Client::Cores>, where the SDK's own code finds it. Holds
its C<client> weakly. A client without core of its own has a
C<Sentry::Internal::Client::Core::NoOp>.

=head1 METHODS

=head2 is_active, get_options, get_integration, flush, close

See L<Sentry::Client>.

=head2 capture_message, capture_exception, capture_event

  my $event_id = $core->capture_message($message, $level, \%hint, $scope);
  my $event_id = $core->capture_exception($exception, \%hint, $scope);
  my $event_id = $core->capture_event(\%event, \%hint, $scope);

Capture with the data of C<$scope> only (none if not given) and return the
event id, or C<undef> if the event was not sent. The message is text or a
L<Sentry::LogEntry>.

=head2 capture_feedback

  my $event_id = $core->capture_feedback(\%feedback, \%hint, $scope);

Captures feedback, see L<Sentry::SDK/"capture_feedback">.

=head2 capture_log, capture_metric

  $core->capture_log(
    { level => 'info', body => 'Order placed', attributes => \%attributes },
    $scope);
  $core->capture_metric(
    { type => 'counter', name => 'orders', value => 1, unit => 'order' },
    $scope);

Add the default attributes and the trace of C<$scope> (else of the
isolation scope), pass the log or metric value to
L<Sentry::SDK/"before_send_log"> or L<Sentry::SDK/"before_send_metric"> and
buffer it for sending in a batch.

=head2 capture_span

  $core->capture_span($span, $scope);

Sends a span that ended (see L<Sentry::Tracing::Span/"end">) with the data
of C<$scope>, see C<Sentry::Internal::Client::Spans>. Spans of a root span
ignored once started (see L<Sentry::Tracing::Span/"ignore">) are counted
instead.

=head2 capture_check_in

  my $check_in_id
    = $core->capture_check_in($check_in, $dynamic_sampling_context);

Sends a C<Sentry::Internal::CheckIn> with release and environment of the
client and the dynamic sampling context of its trace (optional) as
C<trace> envelope header, see L<Sentry::SDK/"capture_check_in">.

=head2 start_session, start_application_session, continue_application_session, end_session, end_application_session, capture_session

  my $session = $core->start_session($isolation_scope, $mode);
  $core->end_session($session, $status);

The sessions of L<Sentry::SDK/"RELEASE HEALTH">
(C<Sentry::Internal::ReleaseHealth::Session>): of the program (mode
C<application>, one per client, continued by the core of the next
L<Sentry::SDK/"init">) or of a request (mode C<request>, see
L<Sentry::Instrumentation::Web::Request>). Ended sessions wait to be sent
together: by C<flush>, by L</send_due> or when one ends a minute or more
after the first of them. Those of requests go to a transport that counts
them itself (e.g. to its sender process) at once. C<start_session>
returns C<undef> without release.

=head2 client

The L<Sentry::Client> of the core; the integrations' hooks get it.

=head2 transport, integrations, prepare_integrations, setup_integrations

The transport and the integrations of the client (a
C<Sentry::Internal::Client::Integrations>), created before the client is
in effect and set up once it is.

=head2 scheduler

What is sent in batches, and when (C<Sentry::Internal::Client::Scheduler>).

=head2 hooks

The client's lifecycle hooks (C<Sentry::Internal::Client::Hooks>): its
parts and integrations act at C<AFTER_INIT>, C<FLUSH> and C<CLOSE>.

=head2 current_stacktrace

The stack of the caller (a C<Sentry::Internal::Stacktrace>), with its local
variables if L<Sentry::SDK/"include_local_variables"> is on.

=head2 local_variables

What takes the variables of the frames of thrown exceptions (a
C<Sentry::Internal::Stacktrace::LocalVariables>), C<undef> if
L<Sentry::SDK/"include_local_variables"> is off.

=head2 stacktrace_options

  my $stacktrace
    = Sentry::Internal::Stacktrace->from_caller($core->stacktrace_options);

The arguments of C<Sentry::Internal::Stacktrace> that the options
(C<project_root>, C<in_app_include>, C<in_app_exclude>,
C<include_source_context>) imply.

=head2 is_sentry_url

Whether a URL is an endpoint of the client's DSN (see
L<Sentry::DSN/"is_endpoint">): the HTTP client integrations leave
requests to it alone.

=head2 should_propagate_trace, org_id, is_tracing_enabled, dynamic_sampling_context

What distributed tracing needs of the options, see
L<Sentry::SDK/"DISTRIBUTED TRACING">.

=head2 downsample_factor

While the transport is unhealthy, traces are sampled with their rate
divided by 2 to the power of this, see
L<Sentry::SDK/"enable_backpressure_handling">. 0 while tracing is
disabled.

=head2 before_start_root_span

Called before a root span starts: patches modules that were loaded
without passing the integrations' C<@INC> hook (see
L<Sentry::Instrumentation::Patcher/"run_pending">).

=head2 drop_buffered_spans_of

  $core->drop_buffered_spans_of($root);

Drops the spans of an ignored root span that wait in the buffer, counted
as C<ignored>.

=head2 send_buffered

  $core->send_buffered;
  $core->send_buffered('log');

Sends what is buffered and must not wait for the next request, e.g. when
a request has ended: the logs and metrics. Ended sessions wait to be
counted until they are due. Or only the named buffers: C<log>,
C<trace_metric>, C<sessions>; dies on others. C<flush> sends everything.

=head2 unit_of_work_ended

A request has ended: sends what is buffered and must not wait for the
next one (see C<send_buffered>), unless a loop sends what is due while it
waits.

=head2 due_check_interval

  my $seconds = $core->due_check_interval($max);

When a loop waiting for requests checks again what is due (see
C<send_due>): after at most C<$max> seconds, sooner if
L<Sentry::SDK/"batch_flush_interval"> is shorter.

=head2 send_due

  $core->disconnect if $core->send_due;

Sends the buffers that are due: those full, or whose oldest item has
waited long enough (L<Sentry::SDK/"batch_flush_interval"> seconds, default
5, for logs and metrics, 60 for ended sessions). Cheap enough to be called
in every pass of a loop when nothing is due; what is due is sent right
away, waiting for Sentry outside of a running L<Mojo::IOLoop> (at most
C<http_timeout> per envelope). For processes serving no requests that
would otherwise send what they buffered only at exit, such as the manager
of a preforking server (see L<Mojolicious::Plugin::SentrySDK/Deployment>
and L<Sentry::Integration::NetServer>). Returns whether anything was sent.

=head2 disconnect

Closes the connection the transport keeps open for the next envelope, if
it has one (see L<Sentry::Transport::Http/disconnect>), e.g. before a
server forks its workers.

=head2 event_from_message, event_from_exception

The event data of a message or an exception. If the throw of the exception
is unknown, the outermost exception value gets the stack of the capture.

=head2 record_lost_event

  $core->record_lost_event($reason, $category, $quantity);

Records data the SDK dropped for the client reports, see
L<Sentry::Transport/"record_lost_event">.

=cut
