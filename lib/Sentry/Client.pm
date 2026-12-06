package Sentry::Client;
use Sentry::Base -base;

use Sentry::JSON                        qw(false true);
use List::Util                          qw(any);
use Sentry::Attachment                  ();
use Sentry::Client::Buffers             ();
use Sentry::Clock                       ();
use Sentry::Client::Feedback            ();
use Sentry::Client::ReleaseHealth       ();
use Sentry::Client::Sender              ();
use Sentry::Client::Spans               ();
use Sentry::Client::Telemetry           ();
use Sentry::Client::Monitor             ();
use POSIX                               ();
use Scalar::Util                        qw(blessed reftype);
use Sentry::DataScrubber                ();
use Sentry::DSN                         ();
use Sentry::Exception                   ();
use Sentry::Grouping                    ();
use Sentry::Hook                        qw(call_hook);
use Sentry::Scope                       ();
use Sentry::Tracing::PropagationTargets ();
use Sentry::Integration                 ();
use Sentry::Integration::Base           ();
use Sentry::Integration::Patcher        ();
use Sentry::Logger                      qw(logger);
use Sentry::Normalizer                  ();
use Sentry::Severity                    ();
use Sentry::Options                     ();
use Sentry::Stacktrace                  ();
use Sentry::Stacktrace::LocalVariables  ();
use Sentry::Stacktrace::Origin          ();
use Sentry::Stacktrace::Registry        ();
use Sentry::Envelope                    ();
use Sentry::Envelope::Item              ();
use Sentry::Session                     qw(APPLICATION);
use Sentry::Transport::ClientReports
  qw(BEFORE_SEND CALLBACK_ERROR EVENT_PROCESSOR INTERNAL_SDK_ERROR SAMPLE_RATE);
use Sentry::Transport::Http ();
use Sentry::Util            qw(random truncate uuid4 without_empty);
use Sentry::Try             qw(try_catch);

use constant _MAX_TAG_VALUE_LENGTH => 200;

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

# Read-only: the lookups by class and the integrations processing events
# are derived from them once
has _integrations =>
  sub ($self) { Sentry::Integration->resolve($self->_options) };
sub integrations ($self) { $self->_integrations }

# Like sentry-python's client with its batchers and session flusher: what
# is sent in batches and how logs, metrics and sessions get there is kept
# apart from the events. The parts get what they use, not the client. The
# sdk metadata, set by init, is the sender's for envelopes, events and logs
# alike.
has _sender => sub ($self) {
  Sentry::Client::Sender->new(
    transport => $self->transport,
    dsn       => $self->_dsn,
    sdk       => $self->_options->sdk_metadata,
  );
};
has buffers => sub ($self) {

  # The client holds the buffers: weakly back
  Scalar::Util::weaken(my $client = $self);
  return Sentry::Client::Buffers->new(
    sender               => $self->_sender,
    batch_flush_interval => $self->_options->{batch_flush_interval},
    sampling_context_of  => sub ($root) {
      return $client ? $root->dynamic_sampling_context($client) : {};
    },
  );
};
has _telemetry => sub ($self) {
  Sentry::Client::Telemetry->new(
    sender  => $self->_sender,
    buffers => $self->buffers,
  );
};
has _spans => sub ($self) {
  Scalar::Util::weaken(my $client = $self);
  Sentry::Client::Spans->new(
    sender            => $self->_sender,
    buffers           => $self->buffers,
    integrations      => $self->_overriding('process_span'),
    integration_names => sub {
      $client ? [map { ref $_ } $client->_active_integrations] : [];
    },
  );
};
has _release_health =>
  sub ($self) { Sentry::Client::ReleaseHealth->new(buffers => $self->buffers) };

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
  Sentry::Tracing::PropagationTargets->new(
    targets => $self->_options->{trace_propagation_targets});
};

sub should_propagate_trace ($self, $url) {
  return $self->_propagation_targets->matches($url);
}

# The organization traces may be continued from, see
# https://develop.sentry.dev/sdk/foundations/trace-propagation/
sub org_id ($self) {
  return $self->_options->{org_id} // ($self->_dsn && $self->_dsn->org_id);
}

sub is_tracing_enabled ($self) {
  return Sentry::Options->is_tracing_enabled($self->_options);
}

# Backpressure handling, see Sentry::Client::Monitor
has _monitor => sub ($self) {
  return undef if !$self->_options->{enable_backpressure_handling};
  return Sentry::Client::Monitor->new(transport => $self->transport);
};

# Root spans are sampled with their rate divided by 2 to the power of it
sub downsample_factor ($self) {
  return 0 if !$self->is_tracing_enabled;
  my $monitor = $self->_monitor or return 0;
  return $monitor->downsample_factor;
}

# The dynamic sampling context of a trace this SDK is the head of: what
# the client knows, and the given values of the trace. As strings, which
# is what baggage and the envelope header carry.
# https://develop.sentry.dev/sdk/telemetry/traces/dynamic-sampling-context/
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
  Sentry::Integration->setup($self->integrations, $self);
}

has _integrations_by_class => sub ($self) {
  +{ map { (ref $_ => $_) } $self->integrations->@* };
};

# Those overriding process_event: the others would return each event as is.
# The option integrations does not require Sentry::Integration::Base.
has _event_processing_integrations =>
  sub ($self) { $self->_overriding('process_event') };

sub _overriding ($self, $method) {
  my $as_is = Sentry::Integration::Base->can($method);
  return [
    grep {
      my $own = $_->can($method);
      $own && $own != $as_is
    } $self->integrations->@*
  ];
}

# Its own integrations only: the client may not be the one in effect, e.g.
# one created for tests. As with event processors, undef drops the event,
# an integration that dies costs its changes only.
sub apply_integrations ($self, $event, $hint = undef) {
  for my $integration ($self->_event_processing_integrations->@*) {
    my $given = $event;
    $event = try_catch(
      sub { $integration->process_event($event, $hint, $self) },
      sub ($error) {
        logger->log(
          ref($integration)
            . " failed to process the event, keeping it as it was: $error");
        return $given;
      }
    ) // return undef;
  }
  return $event;
}

# Modules the application loaded past the integrations' @INC hook (e.g.
# from a directory put in front of it after init) are patched now, so that
# the span tree gets their spans. The client, not the scope: it sets up the
# integrations.
sub before_start_root_span ($self) {
  Sentry::Integration::Patcher::run_pending();
  return;
}

# The instance of the given integration class this client uses, if any.
# Called on every instrumented call.
sub get_integration ($self, $class) {
  return $self->_integrations_by_class->{$class};
}

# Callers pass undef for the default level, too. $message is text or a
# Sentry::LogEntry.
sub event_from_message ($self, $message, $level = undef, $hint = undef) {
  my %event = (
    event_id => $hint && $hint->{event_id},
    level    => $level // Sentry::Severity->Info,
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

  my @chain = Sentry::Exception->new(thrown => $exception)->chain;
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
    level     => ($hint && $hint->{level}) || Sentry::Severity->Error,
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
    or return $is_captured ? $self->_current_stacktrace : undef;

  my $local_variables = $self->local_variables;
  return Sentry::Stacktrace->new(
    caller_frames   => $frames,
    local_variables => $local_variables
      && $local_variables->admit($exception->local_variables),
    $self->stacktrace_options,
  );
}

# The frames are live: their variables are taken here, like sentry-python
# does for the current stack
sub _current_stacktrace ($self) {
  my $stacktrace = Sentry::Stacktrace->from_caller($self->stacktrace_options);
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
  return Sentry::Stacktrace::Origin->new(map { ($_ => $options->{$_}) }
    grep { $options->{$_} } qw(in_app_include in_app_exclude project_root));
};

# Takes the variables of the frames of thrown exceptions, if enabled. Kept:
# the die handler asks at every die, events count what they send.
has local_variables => sub ($self) {
  return undef if !$self->_options->{include_local_variables};
  return Sentry::Stacktrace::LocalVariables->new(origin => $self->_origin);
};

use constant _WITHOUT_STACKTRACE => { feedback => 1 };

# Like sentry-python with attach_stacktrace: messages get the stack of the
# place they were captured at, as current thread. Sentry groups them by it.
sub _attach_stacktrace ($self, $event) {
  return
       if !$self->_options->{attach_stacktrace}
    || _WITHOUT_STACKTRACE->{ $event->{type} // '' }
    || any { defined $event->{$_} } qw(exception stacktrace threads);

  my $stacktrace = $self->_current_stacktrace;
  return if !$stacktrace->frames->@*;

  $event->{threads} = { values =>
      [{ stacktrace => $stacktrace, crashed => false, current => true }] };
  return;
}

# Rethrown, the exception may end the program: it is reported once, as
# sentry-python's dedupe integration does
sub capture_exception ($self, $exception, $hint = undef, $scope = undef) {
  Sentry::Stacktrace::Registry->mark_reported($exception);
  $hint = { original_exception => $exception, ($hint // {})->%* };
  my $event = $self->event_from_exception($exception, $hint);

  return $self->_capture_event($event, $hint, $scope);
}

# Returns the event id, or undef if the feedback was not sent
sub capture_feedback ($self, $feedback, $hint = undef, $scope = undef) {
  my $event = Sentry::Client::Feedback->event($feedback) // return undef;
  return $self->_capture_event($event, $hint, $scope);
}

# Logs and metrics, see Sentry::Client::Telemetry
sub capture_log ($self, $log, $scope = undef) {
  return if $self->_closed;
  $self->_telemetry->capture_log($self->_options, $log, $scope);
  return;
}

sub capture_metric ($self, $metric, $scope = undef) {
  return if $self->_closed;
  $self->_telemetry->capture_metric($self->_options, $metric, $scope);
  return;
}

# A span that ended, see Sentry::Client::Spans. $scope: the data of the
# scopes it is sent with. A closed client takes no more spans.
sub capture_span ($self, $span, $scope = Sentry::Scope->new) {
  return if $self->_closed;
  $self->_spans->capture($self->_options, $span, $scope, $self);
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
# sessions here instead of at exit. Returns whether anything was sent.
sub send_due ($self) {
  return $self->buffers->send_due;
}

# Closes the connection the transport keeps open, e.g. before a server
# forks its workers: each would keep a copy of it
sub disconnect ($self) {
  my $transport = $self->transport;
  $transport->disconnect if $transport->can('disconnect');
  return;
}

# Returns the event id, or undef if the event was not sent. %how: message
# (captured by capture_message)
sub _capture_event ($self, $event, $hint = undef, $scope = undef, %how) {
  return undef if $self->_closed;

  # A copy: event processors add to the hint (e.g. the CGI::Application
  # object), the caller's hash must stay as it is
  return try_catch(
    sub {
      $self->_process_event($event, { ($hint // {})->%* }, $scope, %how);
    },
    sub ($error) {
      logger->error("Capturing the event failed: $error");
      $self->_record_discard(INTERNAL_SDK_ERROR, $event);
      return undef;
    }
  );
}

# For the client reports: what the SDK dropped instead of sending, e.g.
# record_lost_event(sample_rate => 'span')
sub record_lost_event ($self, $reason, $category, $quantity = 1) {
  $self->_sender->record_lost_event($reason, $category, $quantity);
  return;
}

sub _record_discard ($self, $reason, $event) {
  my %quantities
    = Sentry::Envelope::Item->for_event(ref $event eq 'HASH' ? $event : {})
    ->quantities;
  $self->record_lost_event($reason, $_, $quantities{$_})
    for sort keys %quantities;
  return;
}

# Sends what is pending within $timeout seconds (default: the option
# shutdown_timeout, as in sentry-python). Returns whether all was sent. See
# Sentry::SDK->flush.
sub flush ($self, $timeout = undef) {
  $self->buffers->send_all;
  return $self->transport->flush($timeout
      // $self->_options->{shutdown_timeout});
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

# Release health, see Sentry::Client::ReleaseHealth
sub start_session ($self, $scope, $mode = APPLICATION) {
  return $self->_release_health->start_session($self->_options, $scope, $mode);
}

sub continue_application_session ($self, $scope, $previous) {
  return $self->_release_health->continue_application_session($self->_options,
    $scope, $previous->isa(__PACKAGE__) ? $previous->_release_health : undef);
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

# Returns the id of the check-in (a Sentry::CheckIn), or undef if it was
# not sent. Check-ins pass no hooks: before_send is for errors (see
# https://develop.sentry.dev/sdk/telemetry/check-ins/).
sub capture_check_in ($self, $check_in) {
  return undef if $self->_closed;
  my $options = $self->_options;
  $self->_sender->send_items($check_in->to_envelope_item(
    release     => $options->{release},
    environment => $options->{environment},
  ));
  return $check_in->check_in_id;
}

# Spec of release health: errors dropped by sampling or rate limits count,
# those dropped by ignore_errors, event processors and before_send don't.
# Returns the session update to send with the event (a crash).
sub _update_session ($self, $event, $scope, %how) {
  return $self->_release_health->record_event($scope, $event, %how);
}

# The parts of the event filled with arbitrary data by the application or
# integrations must not break serialization or bloat the event, e.g. SQL
# statements of breadcrumbs or header values
sub _normalize_event ($self, $event) {
  my $normalizer = Sentry::Normalizer->for_event($self->_options);
  my %normalized = $event->%*;

  for my $key (qw(contexts extra logentry request user)) {
    $normalized{$key} = $normalizer->normalize($normalized{$key})
      if defined $normalized{$key};
  }

  # Each item on its own: the depth limit is meant for the data inside
  $normalized{breadcrumbs}
    = [map { $normalizer->normalize($_) } $event->{breadcrumbs}->@*]
    if ref $event->{breadcrumbs} eq 'ARRAY';

  # Not the application's data, but the envelope header's
  my $sampling_context = _trace_context($event)->{dynamic_sampling_context};
  my $trace            = _trace_context(\%normalized);
  $trace->{dynamic_sampling_context} = $sampling_context
    if ref $sampling_context eq 'HASH'
    && exists $trace->{dynamic_sampling_context};

  return \%normalized;
}

sub _trace_context ($event) {
  my $contexts = $event->{contexts};
  my $trace    = ref $contexts eq 'HASH' && $contexts->{trace};
  return ref $trace eq 'HASH' ? $trace : {};
}

# A copy: the callbacks may have returned data of others
sub _with_normalized_tags ($event) {
  return $event if ref $event->{tags} ne 'HASH';
  return { $event->%*, tags => _normalize_tags($event->{tags}) };
}

# Sentry's protocol: tag values are strings of at most 200 characters, longer
# ones are dropped. JSON encoders would send numbers as numbers and
# references to scalars as booleans.
sub _normalize_tags ($tags) {
  return { map { ($_ => _tag_value($tags->{$_})) }
    grep { defined $tags->{$_} } keys $tags->%* };
}

sub _tag_value ($value) {
  return $$value ? 'true' : 'false'
    if ref $value eq 'SCALAR'
    || (blessed $value && $value->isa('JSON::PP::Boolean'));

  return truncate("$value", _MAX_TAG_VALUE_LENGTH);
}

sub _apply_client_options ($self, $event) {
  my $options          = $self->_options;
  my $max_value_length = $options->{max_value_length};

  $event->{environment} //= $options->{environment};
  $event->{dist}        //= $options->{dist};
  $event->{release}     //= $options->{release} if $options->{release};
  $event->{server_name} //= $options->{server_name};
  $event->{contexts} = { _default_contexts(), ($event->{contexts} // {})->%* };

  $event->{message} = truncate($event->{message}, $max_value_length)
    if $event->{message};

  # Copies: the exception may come from the caller of capture_event
  if (_first_exception($event)) {
    $event->{exception} = {
      $event->{exception}->%*,
      values => [
        map {
          defined $_->{value}
            ? +{ $_->%*, value => truncate($_->{value}, $max_value_length) }
            : $_
        } $event->{exception}{values}->@*
      ],
    };
  }

  return;
}

sub _default_contexts () {
  state $os = do {
    local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
    my ($name, undef, $version) = eval { POSIX::uname() };
    +{ name => $name // $^O, version => $version };
  };

  # Copies: before_send may change them
  return (
    runtime => { name => 'perl', version => sprintf('%vd', $^V) },
    os      => {%$os},
  );
}

sub get_options ($self) {
  return $self->_options;
}

# A copy down to its packages: the sdk data of the event comes from the
# read-only options, and hooks may change it. Like the official SDKs, only
# integrations that instrument something are listed.
sub _apply_integrations_metadata ($self, $event) {
  my @integrations = $self->_active_integrations;
  my %sdk          = ($event->{sdk} // {})->%*;
  $sdk{packages} = [map { ref eq 'HASH' ? +{%$_} : $_ } $sdk{packages}->@*]
    if ref $sdk{packages} eq 'ARRAY';
  $sdk{integrations} = [map { ref $_ } @integrations] if @integrations;
  $event->{sdk} = \%sdk;
  return;
}

sub _active_integrations ($self) {
  return
    grep { !$_->can('is_active') || $_->is_active } $self->integrations->@*;
}

# Adds common information to events.
#
# The information includes release and environment from `options`,
# breadcrumbs and context (extra, tags and user) from the scope.
#
# Information that is already present in the event is never overwritten. For
# nested objects, such as the context, keys are merged.
#
# @param event The original event.
# @param hint May contain additional information about the original exception.
# @param scope A scope containing event metadata.
# @returns A new event with more information.
sub _prepare_event ($self, $event, $scope, $hint = undef) {
  my %prepared = (
    $event->%*,
    sdk       => $self->_sender->sdk,
    platform  => 'perl',
    event_id  => $event->{event_id}  // ($hint // {})->{event_id} // uuid4(),
    timestamp => $event->{timestamp} // Sentry::Clock::now(),
  );

  $self->_apply_client_options(\%prepared);
  $self->_apply_integrations_metadata(\%prepared);
  $self->_attach_stacktrace(\%prepared);
  _serialize_stacktraces(\%prepared);

  # If we have scope given to us, use it as the base for further modifications.
  # This allows us to prevent unnecessary copying of data if `capture_context`
  # is not provided.
  my $final_scope = $scope;
  if (($hint // {})->{capture_context}) {
    $final_scope
      = ($scope // Sentry::Scope->new)->clone->update($hint->{capture_context});
  }

  # Like sentry-python, the attachments are in the hint for before_send
  $self->_collect_attachments($hint, $final_scope);

  # Event processors get the finished event, so this comes last
  my $result
    = $final_scope
    ? $final_scope->apply_to_event(\%prepared, $hint, $self)
    : $self->apply_integrations(\%prepared, $hint);

  return undef if !$result;
  my $normalized = $self->_normalize_event($result);
  my $scrubber   = Sentry::DataScrubber->in_effect($self->_options,
    $final_scope ? $final_scope->session_cookie : ());
  return $scrubber ? $scrubber->event($normalized) : $normalized;
}

# Until Sentry groups perl by the code of the frames, as it does Python.
# After before_send: a fingerprint it sets wins, source lines it removes
# stay out. A copy: before_send may have returned data of its own.
sub _grouped_by_context_line ($self, $event) {
  return $event
    if !$self->_options->{group_by_context_line}
    || defined $event->{type}
    || defined $event->{fingerprint};
  my @lines = Sentry::Grouping->context_lines($event) or return $event;
  return { $event->%*, fingerprint => ['{{ default }}', @lines] };
}

# Event processors and hooks must see the frames as they are sent, not the
# objects of the SDK. Only now: building the frames reads source files,
# which events dropped by sampling or ignore_errors don't need. Copies: the
# exception may come from the caller of capture_event.
sub _serialize_stacktraces ($event) {
  for my $key (qw(exception threads)) {
    my $values = ref $event->{$key} eq 'HASH' && $event->{$key}{values};
    next if ref $values ne 'ARRAY';
    $event->{$key} = {
      $event->{$key}->%*,
      values => [map { _with_serialized_stacktrace($_) } $values->@*],
    };
  }
  return;
}

sub _with_serialized_stacktrace ($value) {
  my $stacktrace = ref $value eq 'HASH' && $value->{stacktrace};
  return $value
    if !(blessed $stacktrace && $stacktrace->isa('Sentry::Stacktrace'));
  return { $value->%*, stacktrace => $stacktrace->to_payload };
}

# Those given in the hint (e.g. to capture_feedback), then the scope's. One
# with wrong arguments must not cost the event.
sub _collect_attachments ($self, $hint, $scope) {
  $hint->{attachments} = [
    grep {defined} map { _attachment($_) } ($hint->{attachments} // [])->@*,
    $scope ? $scope->attachments->@* : ()
  ];
  return;
}

sub _attachment ($given) {
  return try_catch(
    sub { Sentry::Attachment->from($given) },
    sub ($error) {
      logger->warn("Ignoring an attachment: $error");
      return undef;
    }
  );
}

use constant _BEFORE_SEND_OF_TYPE =>
  { '' => 'before_send', feedback => 'before_send_feedback' };

sub _process_event ($self, $event, $hint, $scope, %how) {
  my $options     = $self->_options;
  my $type        = $event->{type} // '';
  my $is_feedback = $type eq 'feedback';

  # Like sentry-python: ignored errors count as dropped by an event
  # processor. Feedback is neither sampled nor filtered.
  if (!$is_feedback) {
    return $self->_discard(EVENT_PROCESSOR, 'ignore_errors', $event)
      if $self->_is_ignored_error($event, $hint);
    if (random() >= $options->{sample_rate}) {
      my @session_update = $self->_update_session($event, $scope, %how);
      $self->_sender->send_items(@session_update) if @session_update;
      return $self->_discard(SAMPLE_RATE, 'sample_rate', $event);
    }
  }

  my $prepared = $self->_prepare_event($event, $scope, $hint)
    // return $self->_discard(EVENT_PROCESSOR, 'an event processor', $event);

  my $callback_name = _BEFORE_SEND_OF_TYPE->{$type} // 'before_send';
  if (my $callback = $options->{$callback_name}) {
    my ($result, $failed)
      = call_hook($callback_name, $callback, $prepared, $hint);
    return $self->_discard(CALLBACK_ERROR, $callback_name, $prepared)
      if $failed;
    return $self->_discard(BEFORE_SEND, $callback_name, $prepared)
      if !defined $result;
    $prepared = $result;
  }

  # After the callbacks, which often set tags
  $prepared = _with_normalized_tags($prepared);
  $prepared = $self->_grouped_by_context_line($prepared);

  my @session_update
    = $is_feedback ? () : $self->_update_session($prepared, $scope, %how);

  $self->_send_event(_extract_sampling_context($prepared),
    $hint->{attachments}, @session_update);

  return $prepared->{event_id};
}

# Dropping events on purpose is no error, but it is counted
sub _discard ($self, $reason, $by, $event) {
  logger->log("Event discarded by $by");
  $self->_record_discard($reason, $event);
  return undef;
}

# The classes and the regexes of ignore_errors, asked for every error
has _ignored_errors => sub ($self) {
  my @ignored = $self->_options->{ignore_errors}->@*;
  return {
    classes  => [grep { ref ne 'Regexp' } @ignored],
    patterns => [grep { ref eq 'Regexp' } @ignored],
  };
};

# The captured exception is the last value; those before it are its causes
sub _is_ignored_error ($self, $event, $hint) {
  _first_exception($event) or return 0;
  my $exception = $event->{exception}{values}[-1];
  my $original  = $hint->{original_exception};
  my $ignored   = $self->_ignored_errors;

  # Classes of what the event reports, e.g. a string Mojolicious wrapped as
  # the string; isa() is also true for the reference type: "HASH" is meant
  # for die {...}. Objects match their full type as well (e.g.
  # DBIx::Class::Exception[40001]).
  my $reported
    = defined $original
    ? Sentry::Exception->new(thrown => $original)->reported
    : undef;
  return !!1 if any {
    blessed $reported
      ? ($reported->isa($_) && $_ ne reftype $reported)
      || ($exception->{type} // '') eq $_
      : ($exception->{type} // '') eq $_;
  } $ignored->{classes}->@*;

  my @patterns = $ignored->{patterns}->@*;
  return !!0 if !@patterns;

  # Regexes written for messages with the place perl appends still match
  my @messages = (
    $exception->{value} // '',
    defined $original
    ? Sentry::Exception->new(thrown => $original)->message
    : (),
  );
  return !!any {
    my $message = $_;
    any { $message =~ $_ } @patterns;
  } @messages;
}

sub _first_exception ($event) {
  my $exception = $event->{exception};
  return ref $exception eq 'HASH' && ($exception->{values} // [])->[0];
}

# @items: sent along, e.g. the update of a session the event crashed
sub _send_event ($self, $event, $sampling_context, $attachments, @items) {
  my $sent = without_empty($event);

  # before_send may have added attachments as hashes, too
  my $max_size = $self->_options->{max_attachment_size};
  push @items,
    grep {defined}
    map { _attachment_item($_, $max_size) } ($attachments // [])->@*;
  $self->transport->send_envelope(Sentry::Envelope->for_event(
    $sent, $self->_dsn, $sampling_context, @items
  ));
  return;
}

sub _attachment_item ($given, $max_size) {
  my $attachment = _attachment($given) // return undef;
  return $attachment->to_envelope_item($max_size);
}

# Returns the event without the dynamic sampling context of its trace
# context (see Sentry::Scope->apply_to_event), and that context
sub _extract_sampling_context ($event) {
  my $trace = _trace_context($event);
  return ($event, undef) if !exists $trace->{dynamic_sampling_context};

  my %trace   = $trace->%*;
  my $context = delete $trace{dynamic_sampling_context};
  return (
    { $event->%*, contexts => { $event->{contexts}->%*, trace => \%trace } },
    ref $context eq 'HASH' ? $context : undef
  );
}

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
event and passes it to its L<Sentry::Transport>.

Applications capture through L<Sentry::SDK>, which adds the data of the
scopes in effect; there is no need to create a client.

=head1 METHODS

=head2 is_active

False once the client is closed (see L</close>): it captures nothing then.

=head2 get_options

  my $release = $client->get_options->{release};

The options the client uses, an immutable L<Sentry::Options>: validated,
with defaults and the C<SENTRY_*> environment variables applied.

=head2 get_integration

  my $integration = $client->get_integration('Sentry::Integration::DBI');

The instance of the given integration class the client uses, C<undef> if it
uses none.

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

The transport and the integrations of the client, and installing the
integrations.

=head2 apply_integrations

  my $event = $client->apply_integrations(\%event, \%hint);

Passes the event through L<Sentry::Integration::Base/"process_event"> of
the client's integrations, in their order; returns it, or C<undef> if one
dropped it. L<Sentry::Scope/"apply_to_event"> calls it after the error
processors.

=head2 local_variables

What takes the variables of the frames of thrown exceptions (a
L<Sentry::Stacktrace::LocalVariables>), C<undef> if
L<Sentry::SDK/"include_local_variables"> is off.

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
L<Sentry::Integration::Patcher/"run_pending">).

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

The sessions of L<Sentry::SDK/"RELEASE HEALTH"> (L<Sentry::Session>): of
the program (mode C<application>, one per client, continued by the client
of the next L<Sentry::SDK/"init">) or of a request (mode C<request>, see
L<Sentry::Web::Request>). Ended sessions wait to be sent together: by
L</flush>, or when one ends a minute or more after the first of them.
C<start_session> returns C<undef> without release.

=head2 capture_check_in

  my $check_in_id = $client->capture_check_in($check_in);

Sends a L<Sentry::CheckIn> with release and environment of the client, see
L<Sentry::SDK/"capture_check_in">.

=head2 capture_feedback

  my $event_id = $client->capture_feedback(\%feedback, \%hint, $scope);

Captures feedback, see L<Sentry::SDK/"capture_feedback">.

=head2 capture_span

  $client->capture_span($span, $scope);

Sends a span that ended (see L<Sentry::Tracing::Span/"end">) with the data
of C<$scope>, see L<Sentry::Client::Spans>: the attributes every span
gets, the scopes' data for the root span, the integrations'
L<Sentry::Integration::Base/"process_span">, scrubbing,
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

  my $stacktrace = Sentry::Stacktrace->from_caller($client->stacktrace_options);

The arguments of L<Sentry::Stacktrace> that the options (C<project_root>,
C<in_app_include>, C<in_app_exclude>, C<include_source_context>) imply.

=head2 record_lost_event

  $client->record_lost_event($reason, $category, $quantity);

Records data the SDK dropped for the client reports, see
L<Sentry::Transport/"record_lost_event">.

=head2 buffers

What is sent in batches (L<Sentry::Client::Buffers>).

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::Client::NoOp>, L<Sentry::Transport>

=cut
