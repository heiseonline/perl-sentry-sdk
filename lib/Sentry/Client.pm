package Sentry::Client;
use Sentry::Internal::Base -base;

use Sentry::Internal::JSON                           qw(false true);
use Sentry::Internal::Client::Buffers                ();
use Sentry::Internal::Client::EventPipeline          ();
use Sentry::Internal::Client::EventPipeline::Capture ();
use Sentry::Internal::Client::Integrations           ();
use Sentry::Internal::Event::Feedback                ();
use Sentry::Internal::ReleaseHealth                  ();
use Sentry::Internal::Client::Sender                 ();
use Sentry::Internal::Client::Spans                  ();
use Sentry::Internal::Telemetry                      ();
use Sentry::Internal::Client::Backpressure           ();
use List::Util                                       qw(max);
use Scalar::Util                                     qw(blessed);
use Sentry::Internal::Deadline                       ();
use Sentry::DSN                                      ();
use Sentry::Internal::Exception                      ();
use Sentry::Internal::Tracing::PropagationTargets    ();
use Sentry::Instrumentation::Patcher                 ();
use Sentry::Internal::Logger                         qw(logger);
use Sentry::Severity                                 ();
use Sentry::Options                                  ();
use Sentry::Internal::Stacktrace                     ();
use Sentry::Internal::Stacktrace::LocalVariables     ();
use Sentry::Internal::Stacktrace::Origin             ();
use Sentry::Internal::Stacktrace::Registry           ();
use Sentry::Internal::ReleaseHealth::Session         qw(APPLICATION);
use Sentry::Transport::Http                          ();
use Sentry::Internal::Try                            qw(try_catch);

has _dsn => sub ($self) { Sentry::DSN->parse($self->_options->{dsn}) };

# Read-only, given to new: what the client derives from them is built once
sub _options ($self) { $self->{_options} }
has '_options';
has transport => sub ($self) {
  my $transport = $self->_options->{transport} // Sentry::Transport::Http::;
  return
    ref $transport ? $transport : $transport->from_options($self->_options);
};
has _closed => 0;

# Read-only: defaults are added once their module is loaded, see
# Sentry::Internal::Client::Integrations
has _integrations => sub ($self) {
  Sentry::Internal::Client::Integrations->from_options($self->_options);
};
sub integrations ($self) { $self->_integrations }

# What is sent in batches and how logs, metrics and sessions get there is
# kept apart from the events. The parts get what they use, not the client. The
# sdk metadata, set by init, is the sender's for envelopes, events and logs
# alike.
has _sender => sub ($self) {
  Sentry::Internal::Client::Sender->new(
    transport => $self->transport,
    dsn       => $self->_dsn,
    sdk       => $self->_options->sdk_metadata,
  );
};
has buffers => sub ($self) {

  # The client holds the buffers: weakly back
  Scalar::Util::weaken(my $client = $self);
  return Sentry::Internal::Client::Buffers->new(
    sender               => $self->_sender,
    batch_flush_interval => $self->_options->{batch_flush_interval},
    sampling_context_of  => sub ($root) {
      return $client ? $root->dynamic_sampling_context($client) : {};
    },
  );
};
has _telemetry => sub ($self) {
  Sentry::Internal::Telemetry->new(
    options => $self->_options,
    sender  => $self->_sender,
    buffers => $self->buffers,
  );
};
has _spans => sub ($self) {
  Sentry::Internal::Client::Spans->new(
    options      => $self->_options,
    sender       => $self->_sender,
    buffers      => $self->buffers,
    integrations => $self->integrations,
  );
};
has _release_health => sub ($self) {
  Sentry::Internal::ReleaseHealth->new(
    options => $self->_options,
    buffers => $self->buffers,
  );
};

# The way of errors, messages and feedback, see
# Sentry::Internal::Client::EventPipeline
has _event_pipeline => sub ($self) {
  Sentry::Internal::Client::EventPipeline->new(
    options        => $self->_options,
    sender         => $self->_sender,
    release_health => $self->_release_health,
    integrations   => $self->integrations,
  );
};

sub new ($class, @args) {
  my $self    = $class->SUPER::new(@args);
  my $options = $self->{_options} // {};
  $self->{_options}
    = blessed $options && $options->isa('Sentry::Options')
    ? $options
    : Sentry::Options->new($options);
  $self->_warn_about_plain_http;

  # A transport that cannot be created fails here, not with every event.
  # Building it opens nothing: connections and the sender process are
  # made on the first envelope, after a server forked its workers.
  try_catch(sub { $self->transport },
    sub ($error) { die "its transport could not be created: $error" });
  return $self;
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

has _propagation_targets => sub ($self) {
  Sentry::Internal::Tracing::PropagationTargets->new(
    targets => $self->_options->{trace_propagation_targets});
};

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
  return $self->_options->{org_id} // ($self->_dsn && $self->_dsn->org_id);
}

sub is_tracing_enabled ($self) {
  return Sentry::Options->is_tracing_enabled($self->_options);
}

# Backpressure handling, see Sentry::Internal::Client::Backpressure
has _backpressure => sub ($self) {
  return undef if !$self->_options->{enable_backpressure_handling};
  return Sentry::Internal::Client::Backpressure->new(
    transport => $self->transport);
};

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
    release     => $options->{release},
    environment => $options->{environment},
    %trace,
  );
  return { map { defined $context{$_} ? ($_ => "$context{$_}") : () }
      keys %context };
}

sub setup_integrations ($self) {
  $self->integrations->setup($self);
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
  return $self->_integrations->get($class);
}

# Callers pass undef for the default level, too. $message is text or a
# Sentry::LogEntry.
sub event_from_message ($self, $message, $level = undef, $hint = undef) {
  my %event = (
    event_id => $hint && $hint->{event_id},
    level    => $level // Sentry::Severity::INFO,
    blessed $message && $message->isa('Sentry::LogEntry')
    ? (logentry => $message->to_payload)
    : (message => $message),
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

# The exception and its causes become exception values, oldest first. A
# chain is linked by exception_id/parent_id, the most recent one has id 0.
sub event_from_exception ($self, $exception, $hint = undef, $scope = undef) {
  my %mechanism = (type => 'generic', (($hint // {})->{mechanism} // {})->%*);
  $mechanism{handled} = ($mechanism{handled} // 1) ? true : false;

  my @chain = Sentry::Internal::Exception->new(thrown => $exception)->chain;
  my @values;
  for my $id (0 .. $#chain) {
    my $value = $self->_exception_value($chain[$id], $id == 0);

    $value->{mechanism}
      = { %mechanism, @chain > 1 ? (exception_id => $id) : () };
    $value->{mechanism}->@{qw(type source parent_id)}
      = ('chained', $chain[$id]->source, $id - 1)
      if $id > 0;

    unshift @values, $value;
  }

  return {
    event_id  => $hint && $hint->{event_id},
    level     => ($hint && $hint->{level}) || Sentry::Severity::ERROR,
    exception => { values => \@values },
  };
}

sub _exception_value ($self, $exception, $is_captured) {
  my $stacktrace = $self->_stacktrace_of($exception, $is_captured);
  my $module     = $exception->module;
  return {
    type  => $exception->type,
    value => $exception->value,
    defined $module                        ? (module     => $module)     : (),
    $stacktrace && $stacktrace->frames->@* ? (stacktrace => $stacktrace) : (),
  };
}

# Without a known stack the best we have is the capturing call site, which
# an exception of other languages would have in its traceback, too
sub _stacktrace_of ($self, $exception, $is_captured) {
  my $frames = $exception->caller_frames
    or return $is_captured ? $self->current_stacktrace : undef;

  my $local_variables = $self->local_variables;
  return Sentry::Internal::Stacktrace->new(
    caller_frames   => $frames,
    local_variables => $local_variables
      && $local_variables->admit($exception->local_variables),
    $self->stacktrace_options,
  );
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
  return (
    origin                 => $self->_origin,
    include_source_context => $self->_options->{include_source_context},
    source_context_exclude => $self->_options->{source_context_exclude} // [],
  );
}

# For every stack trace the client takes, and its local variables
has _origin => sub ($self) {
  my $options = $self->_options;
  return Sentry::Internal::Stacktrace::Origin->new(
    map { ($_ => $options->{$_}) }
    grep { $options->{$_} } qw(in_app_include in_app_exclude project_root));
};

# Takes the variables of the frames of thrown exceptions, if enabled. Kept:
# the die handler asks at every die, events count what they send.
has local_variables => sub ($self) {
  return undef if !$self->_options->{include_local_variables};
  return Sentry::Internal::Stacktrace::LocalVariables->new(
    origin => $self->_origin);
};

# Rethrown, the exception may end the program: it is reported once
sub capture_exception ($self, $exception, $hint = undef, $scope = undef) {
  Sentry::Internal::Stacktrace::Registry->mark_reported($exception);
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
  $self->_spans->capture($span, $scope, $self);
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
  $self->buffers->send_buffered(@names);
  return;
}

# Cheap enough for every pass of a loop: a process serving no requests,
# such as the manager of a preforking server, sends its logs, metrics and
# sessions here instead of at exit, and a daemon gets a new session each
# day. Returns whether anything was sent.
sub send_due ($self) {
  $self->_release_health->renew_application_session;
  return $self->buffers->send_due;
}

# Closes the connection the transport keeps open, e.g. before a server
# forks its workers: each would keep a copy of it
sub disconnect ($self) {
  my $transport = $self->transport;
  $transport->disconnect if $transport->can('disconnect');
  return;
}

# Returns the event id, or undef if the event was not sent. $event: a
# Sentry::Internal::Event or its data. %how: message (captured by capture_message).
sub _capture_event ($self, $event, $hint = undef, $scope = undef, %how) {
  return undef if $self->_closed;

  my $sent = $self->_event_pipeline->run(
    $event,
    Sentry::Internal::Client::EventPipeline::Capture->new(
      client     => $self,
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
sub flush ($self, $timeout = undef) {
  my $deadline = Sentry::Internal::Deadline->after(max 0,
    $timeout // $self->_options->{shutdown_timeout});
  my $transport = $self->transport;
  my $send_all  = sub { $self->buffers->send_all };
  $transport->can('sending_by')
    ? $transport->sending_by($deadline, $send_all)
    : $send_all->();
  return $transport->flush($deadline->remaining);
}

# Like flush, but the client captures nothing afterwards: the session of
# the program ends
sub close ($self, $timeout = undef) {
  $self->end_application_session;
  my $flushed = $self->flush($timeout);
  $self->_closed(1);
  $self->_release_health->close;
  return $flushed;
}

# Release health, see Sentry::Internal::ReleaseHealth
sub start_session ($self, $scope, $mode = APPLICATION) {
  return $self->_release_health->start_session($scope, $mode);
}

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
      release     => $options->{release},
      environment => $options->{environment},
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

Sentry::Client - Turns captured data into events and hands them to the transport

=head1 SYNOPSIS

  my $client = Sentry::SDK->get_client;

  if (my $dbi = $client->get_integration('Sentry::Integration::DBI')) {
    ...
  }

  $client->flush(5) or warn 'not everything was sent to Sentry';

=head1 DESCRIPTION

L<Sentry::SDK/"init"> creates the client from the options and puts it on the
global scope; L<Sentry::SDK/"get_client"> returns it (before C<init>, and
without DSN and C<transport>, a L<Sentry::Client::NoOp> with the same
interface). The client applies the options (sampling, L<Sentry::SDK/"ignore_errors">,
L<Sentry::SDK/"before_send">, limits...) and the data of the scopes to an
event and passes it to its L<Sentry::Transport>, in the steps of
C<Sentry::Internal::Client::EventPipeline>.

Applications capture through L<Sentry::SDK>, which adds the data of the
scopes in effect; there is no need to create a client.

Methods that return objects of classes under C<Sentry::Internal::>
(C<integrations>, C<current_stacktrace>, C<local_variables>,
C<stacktrace_options>, C<buffers>) serve the SDK's own modules: those
objects are opaque to applications and may change in any release.

=head1 METHODS

=head2 is_active

False once the client is closed (see L</close>): it captures nothing then.
L<Sentry::Client::NoOp>, the client before L<Sentry::SDK/"init"> and
without DSN, is never active.

=head2 get_options

  my $release = $client->get_options->release;

The options the client uses, an immutable L<Sentry::Options>: validated,
with defaults and the C<SENTRY_*> environment variables applied.

=head2 get_integration

  my $integration = $client->get_integration('Sentry::Integration::DBI');

The instance of the given integration class the client uses, C<undef> if it
uses none. A default integration is used once the application loaded a
module it instruments.

=head2 flush

  my $all_sent = $client->flush($timeout);

Sends what is pending within C<$timeout> seconds (default:
L<Sentry::SDK/"shutdown_timeout">) and returns whether all of it was sent,
see L<Sentry::SDK/"flush">.

=head2 close

  my $all_sent = $client->close($timeout);

Like L</flush>, but the client captures nothing afterwards.

=head1 INTERNAL METHODS

Used by the SDK and its integrations; not part of the public API, may
change without notice.

=head2 new

  my $client = Sentry::Client->new(_options => \%options);

Creates a client from the options of L<Sentry::SDK/"init">, with its
transport; dies if the transport cannot be created.

=head2 transport, integrations, setup_integrations

The transport and the integrations of the client (a
C<Sentry::Internal::Client::Integrations>), and installing the integrations.

=head2 current_stacktrace

  my $stacktrace = $client->current_stacktrace;

The stack of the caller (a C<Sentry::Internal::Stacktrace>), with its local
variables if L<Sentry::SDK/"include_local_variables"> is on.

=head2 local_variables

What takes the variables of the frames of thrown exceptions (a
C<Sentry::Internal::Stacktrace::LocalVariables>), C<undef> if
L<Sentry::SDK/"include_local_variables"> is off.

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

Called by L<Sentry::Scope/"start_span"> before a root span starts: patches modules that
were loaded without passing the integrations' C<@INC> hook (see
L<Sentry::Instrumentation::Patcher/"run_pending">).

=head2 capture_message, capture_exception, capture_event

  my $event_id = $client->capture_message($message, $level, \%hint, $scope);
  my $event_id = $client->capture_exception($exception, \%hint, $scope);
  my $event_id = $client->capture_event(\%event, \%hint, $scope);

Capture with the data of C<$scope> only (none if not given) and return the
event id, or C<undef> if the event was not sent. Use the functions of
L<Sentry::SDK>, which pass the data of all scopes in effect. The message is
text or a L<Sentry::LogEntry>.

=head2 start_session, continue_application_session, end_session, end_application_session, capture_session

  my $session = $client->start_session($isolation_scope, $mode);
  $client->end_session($session, $status);

The sessions of L<Sentry::SDK/"RELEASE HEALTH"> (C<Sentry::Internal::ReleaseHealth::Session>): of
the program (mode C<application>, one per client, continued by the client
of the next L<Sentry::SDK/"init">) or of a request (mode C<request>, see
L<Sentry::Instrumentation::Web::Request>). Ended sessions wait to be sent together: by
L</flush>, by L</send_due> or when one ends a minute or more after the
first of them. Those of requests go to a transport that counts them itself
(e.g. to its sender process) at once.
C<start_session> returns C<undef> without release.

=head2 capture_check_in

  my $check_in_id
    = $client->capture_check_in($check_in, $dynamic_sampling_context);

Sends a C<Sentry::Internal::CheckIn> with release and environment of the client and
the dynamic sampling context of its trace (a hash reference, optional) as
C<trace> envelope header, see L<Sentry::SDK/"capture_check_in">.

=head2 capture_feedback

  my $event_id = $client->capture_feedback(\%feedback, \%hint, $scope);

Captures feedback, see L<Sentry::SDK/"capture_feedback">.

=head2 capture_span

  $client->capture_span($span, $scope);

Sends a span that ended (see L<Sentry::Tracing::Span/"end">) with the data
of C<$scope>, see C<Sentry::Internal::Client::Spans>: the attributes every span
gets, the scopes' data for the root span, the integrations'
L<Sentry::Integration::Base/"process_span">,
L<Sentry::SDK/"before_send_span">, and into the buffer of its trace.
Spans of a root span ignored once started (see
L<Sentry::Tracing::Span/"ignore">) are counted instead.

=head2 drop_buffered_spans_of

  $client->drop_buffered_spans_of($root);

Drops the spans of an ignored root span that wait in the buffer, counted
as C<ignored>.

=head2 capture_log, capture_metric

  $client->capture_log(
    { level => 'info', body => 'Order placed', attributes => \%attributes },
    $scope);
  $client->capture_metric(
    { type => 'counter', name => 'orders', value => 1, unit => 'order' },
    $scope);

Add the default attributes and the trace of C<$scope> (else of the
isolation scope), pass the log or metric value to
L<Sentry::SDK/"before_send_log"> or L<Sentry::SDK/"before_send_metric"> and
buffer it for sending in a batch. Use L<Sentry::SDK/"logger"> and
L<Sentry::SDK/"metrics">.

=head2 send_buffered

  $client->send_buffered;
  $client->send_buffered('log');

Sends what is buffered and must not wait for the next request, e.g. when
a request has ended: the logs and metrics. Ended sessions wait to be
counted until they are due. Or only the named buffers: C<log>,
C<trace_metric>, C<sessions>; dies on others. L</flush> sends everything.

=head2 send_due

  $client->disconnect if $client->send_due;

Sends the buffers that are due: those full, or whose oldest item has
waited long enough (L<Sentry::SDK/"batch_flush_interval"> seconds, default
5, for logs and metrics, 60 for ended sessions).
Cheap enough to be called in every pass of a loop when nothing is due; what
is due is sent right away, waiting for Sentry outside of a running
L<Mojo::IOLoop> (at most C<http_timeout> per envelope). For processes serving no
requests that would otherwise send what they buffered only at exit, such
as the manager of a preforking server (see
L<Mojolicious::Plugin::SentrySDK/Deployment> and
L<Sentry::Integration::NetServer>). Returns whether anything was sent.

=head2 disconnect

  $client->disconnect;

Closes the connection the transport keeps open for the next envelope, if
it has one (see L<Sentry::Transport::Http/disconnect>), e.g. before a
server forks its workers.

=head2 event_from_message, event_from_exception

The event data of a message or an exception.

=head2 stacktrace_options

  my $stacktrace = Sentry::Internal::Stacktrace->from_caller($client->stacktrace_options);

The arguments of C<Sentry::Internal::Stacktrace> that the options (C<project_root>,
C<in_app_include>, C<in_app_exclude>, C<include_source_context>) imply.

=head2 record_lost_event

  $client->record_lost_event($reason, $category, $quantity);

Records data the SDK dropped for the client reports, see
L<Sentry::Transport/"record_lost_event">.

=head2 buffers

What is sent in batches (C<Sentry::Internal::Client::Buffers>).

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::Client::NoOp>, L<Sentry::Transport>

=cut
