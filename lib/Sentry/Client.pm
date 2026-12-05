package Sentry::Client;
use Sentry::Base -base;

use Sentry::JSON                     qw(false true);
use List::Util                       qw(any);
use Sentry::Attachment               ();
use Sentry::Attributes               qw(typed_attributes);
use Sentry::Client::Buffer::Batch    ();
use Sentry::Client::Buffer::Sessions ();
use Sentry::Client::Monitor          ();
use POSIX                            ();
use Scalar::Util                     qw(blessed reftype);
use Socket                           qw(AF_INET AF_INET6 inet_ntop inet_pton);
use Sentry::DataScrubber             ();
use Sentry::DSN                      ();
use Sentry::Exception                ();
use Sentry::Grouping                 ();
use Sentry::Scope                    ();
use Sentry::Tracing::PropagationTargets ();
use Sentry::Integration                 ();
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
use Sentry::Runtime                     ();
use Sentry::Session                     qw(APPLICATION);
use Sentry::Transport::ClientReports
  qw(BEFORE_SEND CALLBACK_ERROR EVENT_PROCESSOR INTERNAL_SDK_ERROR SAMPLE_RATE);
use Sentry::Transport::Http ();
use Sentry::Util qw(is_finite_number random truncate uuid4 without_empty);
use Time::HiRes  qw(time);
use Sentry::Try  qw(try_catch);

use constant _MAX_TAG_VALUE_LENGTH => 200;

# Values of the data of an event (see Sentry::Normalizer): even a value per
# few bytes is beyond the 1 MB of an event that sentry-python keeps to and
# Relay accepts
use constant _MAX_EVENT_NODES => 100_000;

# Relay accepts at most 100 items per envelope
use constant _MAX_ITEMS_PER_ENVELOPE => 100;

# Loopback and private networks: a DSN pointing there is a local or
# in-house relay. Only IP literals count, a host name may resolve anywhere.
use constant _PRIVATE_NETWORKS => (
  [AF_INET,  '10.0.0.0',    8],
  [AF_INET,  '172.16.0.0',  12],
  [AF_INET,  '192.168.0.0', 16],
  [AF_INET,  '127.0.0.0',   8],
  [AF_INET,  '169.254.0.0', 16],
  [AF_INET6, '::1',         128],
  [AF_INET6, 'fc00::',      7],
  [AF_INET6, 'fe80::',      10],
);

use constant
  _IPV4_MAPPED_PREFIX => substr inet_pton(AF_INET6, '::ffff:0.0.0.0'),
  0, 12;

has _dsn      => sub ($self) { Sentry::DSN->parse($self->_options->{dsn}) };
has _options  => sub { {} };
has transport => sub ($self) {
  my $transport = $self->_options->{transport} // Sentry::Transport::Http::;
  return
    ref $transport ? $transport : $transport->from_options($self->_options);
};
has _closed => 0;
has integrations =>
  sub ($self) { Sentry::Integration->resolve($self->_options) };
has _application_session => undef;

# By the type of the envelope items they send. Logs go in batches of at
# most 100 (the most an envelope may carry), metrics of 1000, as in
# sentry-python; sessions are counted for a minute.
has _buffers => sub {
  return {
    sessions     => Sentry::Client::Buffer::Sessions->new,
    log          => _batch(log          => 100),
    trace_metric => _batch(trace_metric => 1000),
  };
};

sub _batch ($item_type, $max_items) {
  return Sentry::Client::Buffer::Batch->new(
    item_type => $item_type,
    max_items => $max_items
  );
}

# The order in which they are sent at a flush
use constant _BUFFERS => qw(sessions log trace_metric);

# sentry.timestamp.sequence of the metrics: their order within a
# timestamp, counted from the init
has _metric_sequence => 0;

# The item types whose before_send hook is running
has _in_telemetry_hook => sub { {} };

sub new ($class, @args) {
  my $self    = $class->SUPER::new(@args);
  my $options = $self->_options;
  $self->_options(Sentry::Options->new($options))
    if !(blessed $options && $options->isa('Sentry::Options'));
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
  my $dsn  = $self->_dsn or return;
  my $host = $dsn->host // '';
  return
       if $dsn->protocol ne 'http'
    || lc $host eq 'localhost'
    || _is_private_address($host =~ s/\A\[(.*)\]\z/$1/r);

  logger->warn('The DSN uses http: events are sent unencrypted');
  return;
}

# The zone of a link-local IPv6 address (fe80::1%eth0, in URLs %25eth0)
# does not change the network, nor does writing an IPv4 address as
# IPv4-mapped IPv6 one (::ffff:10.0.0.1)
sub _is_private_address ($host) {
  $host =~ s/%.*\z//s;
  my $ipv6   = inet_pton(AF_INET6, $host);
  my $length = length _IPV4_MAPPED_PREFIX;
  return _is_private_address(inet_ntop(AF_INET, substr $ipv6, $length))
    if defined $ipv6 && substr($ipv6, 0, $length) eq _IPV4_MAPPED_PREFIX;

  for my $network (_PRIVATE_NETWORKS) {
    my ($family, $address, $prefix_length) = $network->@*;
    my $packed = inet_pton($family, $host) // next;
    my $mask   = pack 'B*', '1' x $prefix_length;
    $mask .= "\0" x (length($packed) - length $mask);
    return 1 if ($packed & $mask) eq (inet_pton($family, $address) & $mask);
  }
  return 0;
}

# Persistent processes recreate closures over request objects per request.
# Replacing just them keeps the client, its transport and its integrations.
sub update_callbacks ($self, $options) {
  my $given = Sentry::Options->with_forced($options);
  $self->_options($self->_options->with(
    { map { ($_ => $given->{$_}) } Sentry::Options->callback_names }
  ));
  return;
}

sub is_active ($self) {
  return !$self->_closed;
}

sub should_propagate_trace ($self, $url) {
  return Sentry::Tracing::PropagationTargets->matches(
    $self->_options->{trace_propagation_targets}, $url);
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

# Transactions are sampled with their rate divided by 2 to the power of it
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
    environment => $options->{environment} // 'production',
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

sub _origin ($self) {
  my $options = $self->_options;
  return Sentry::Stacktrace::Origin->new(map { ($_ => $options->{$_}) }
    grep { $options->{$_} } qw(in_app_include in_app_exclude project_root));
}

# Takes the variables of the frames of thrown exceptions, if enabled. Kept:
# the die handler asks at every die, events count what they send.
has local_variables => sub ($self) {
  return undef if !$self->_options->{include_local_variables};
  return Sentry::Stacktrace::LocalVariables->new(origin => $self->_origin);
};

use constant _WITHOUT_STACKTRACE => { transaction => 1, feedback => 1 };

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

# https://develop.sentry.dev/sdk/telemetry/feedbacks/
use constant _FEEDBACK_FIELDS => {
  associated_event_id => 'associated_event_id',
  email               => 'contact_email',
  message             => 'message',
  name                => 'name',
  url                 => 'url',
};

# Sentry rejects longer messages
use constant _MAX_FEEDBACK_LENGTH => 4096;

# Returns the event id, or undef if the feedback was not sent
sub capture_feedback ($self, $feedback, $hint = undef, $scope = undef) {
  my %feedback = $feedback->%*;
  if (my @unknown = sort grep { !_FEEDBACK_FIELDS->{$_} } keys %feedback) {
    logger->warn("Ignoring unknown feedback fields @unknown");
    delete @feedback{@unknown};
  }
  if (!defined $feedback{message} || $feedback{message} !~ /\S/) {
    logger->warn('Dropping feedback without message');
    return undef;
  }
  if (length $feedback{message} > _MAX_FEEDBACK_LENGTH) {
    logger->warn('Cutting the feedback message at '
        . _MAX_FEEDBACK_LENGTH
        . ' characters, Sentry rejects longer ones');
    $feedback{message} = truncate("$feedback{message}", _MAX_FEEDBACK_LENGTH);
  }
  if (defined $feedback{associated_event_id}) {
    my $id = $feedback{associated_event_id} =~ tr/-//dr;
    if ($id =~ /\A[0-9a-fA-F]{32}\z/) {
      $feedback{associated_event_id} = lc $id;
    } else {
      logger->warn(
        "Ignoring associated_event_id '$feedback{associated_event_id}': no event id"
      );
      delete $feedback{associated_event_id};
    }
  }

  return $self->_capture_event(
    {
      type     => 'feedback',
      level    => Sentry::Severity->Info,
      contexts => {
        feedback => {
          map  { (_FEEDBACK_FIELDS->{$_} => "$feedback{$_}") }
          grep { defined $feedback{$_} } keys %feedback
        }
      },
    },
    $hint, $scope
  );
}

# Logs and metrics, see https://develop.sentry.dev/sdk/telemetry/logs/ and
# https://develop.sentry.dev/sdk/telemetry/metrics/. Unlike events, they
# take only the trace, the span and the user of $scope.

use constant _SEVERITY_NUMBERS =>
  { trace => 1, debug => 5, info => 9, warn => 13, error => 17, fatal => 21 };

sub capture_log ($self, $log, $scope = undef) {
  return if $self->_closed;

  my $level  = $log->{level} // '';
  my $number = _SEVERITY_NUMBERS->{$level};
  return logger->warn("Dropping a log of unknown level '$level'") if !$number;
  return logger->warn('Dropping a log without body') if !defined $log->{body};

  my ($attributes, $body)
    = $self->_scrubbed_telemetry($scope, $log->{attributes}, "$log->{body}");
  $self->_buffer(
    log => {
      timestamp       => $log->{timestamp} // time,
      level           => $level,
      severity_number => $number,
      body            => $body,
      $self->_trace_fields($scope),
      attributes => { $self->_default_attributes($scope), $attributes->%* },
    }
  );
  return;
}

use constant _METRIC_TYPES =>
  { map { ($_ => 1) } qw(counter gauge distribution) };

sub capture_metric ($self, $metric, $scope = undef) {
  return if $self->_closed;

  my ($type, $name, $value) = $metric->@{qw(type name value)};
  my $problem
    = !_METRIC_TYPES->{ $type // '' } ? "unknown type '@{[ $type // '' ]}'"
    : !defined $name || ref $name || !length $name ? 'no name'
    : !is_finite_number($value)                    ? 'no finite number as value'
    :                                                undef;
  return logger->warn(sprintf q{Dropping the metric '%s': %s}, $name // '',
    $problem)
    if defined $problem;

  my ($attributes) = $self->_scrubbed_telemetry($scope, $metric->{attributes});
  my $sequence = $self->_metric_sequence;
  $self->_metric_sequence($sequence + 1);
  $self->_buffer(
    trace_metric => {
      timestamp => $metric->{timestamp} // time,
      type      => $type,
      name      => "$name",
      value     => 0+ $value,
      defined $metric->{unit} ? (unit => "$metric->{unit}") : (),
      $self->_trace_fields($scope),
      attributes => {
        $self->_default_attributes($scope),
        'sentry.timestamp.sequence' => $sequence,
        $attributes->%*
      },
    }
  );
  return;
}

# Without scope, the trace of the unit of work
sub _trace_fields ($self, $scope) {
  my ($trace_id, $span_id)
    = ($scope // Sentry::Scope->get_isolation_scope)->trace_ids;
  return (trace_id => $trace_id, defined $span_id ? (span_id => $span_id) : ());
}

# Like sentry-python, the user only with send_default_pii
sub _default_attributes ($self, $scope) {
  my $options = $self->_options;
  my $sdk     = $self->_sdk // {};
  my $user    = ($options->{send_default_pii} && $scope && $scope->user) || {};
  my %attributes = (
    'sentry.sdk.name'    => $sdk->{name},
    'sentry.sdk.version' => $sdk->{version},
    'sentry.environment' => $options->{environment} // 'production',
    'sentry.release'     => $options->{release},
    'server.address'     => $options->{server_name},
    'user.id'            => defined $user->{id} ? "$user->{id}" : undef,
    'user.name'          => $user->{username},
    'user.email'         => $user->{email},
  );
  return
    map { ($_ => $attributes{$_}) }
    grep { defined $attributes{$_} } keys %attributes;
}

# The application's attributes are scrubbed like the extra data of an
# event, and the body of a log like its message, by the event scrubber in
# effect: it may scrub nothing else. References are normalized first like
# event data: cycles would never end, objects (e.g. URIs) are scrubbed as
# their string or TO_JSON data.
sub _scrubbed_telemetry ($self, $scope, $attributes, $body = undef) {
  my $normalizer = $self->_normalizer;
  my %normalized = ref $attributes eq 'HASH' ? $attributes->%* : ();
  $_ = $normalizer->normalize($_) for grep {ref} values %normalized;
  my $scrubber = $self->_event_scrubber($scope) or return (\%normalized, $body);

  my $scrubbed = $scrubber->event({
    extra => \%normalized,
    defined $body ? (logentry => { formatted => $body }) : (),
  });
  return ({}, $body) if ref $scrubbed ne 'HASH';
  my $logentry = $scrubbed->{logentry};
  return (
    ref $scrubbed->{extra} eq 'HASH' ? $scrubbed->{extra}              : {},
    ref $logentry eq 'HASH'          ? $logentry->{formatted} // $body : $body
  );
}

sub _sdk ($self) {
  return ($self->_options->{_metadata} // {})->{sdk};
}

use constant _TELEMETRY_HOOK =>
  { log => 'before_send_log', trace_metric => 'before_send_metric' };

# The hook sees attributes as they were given; they are typed after it
# A hook logging through the SDK would log again and again: what it logs
# is dropped, as in sentry-python. A metric recorded in before_send_log is
# no recursion and is sent.
sub _buffer ($self, $type, $telemetry) {
  my $in_hook   = $self->_in_telemetry_hook;
  my $hook_name = _TELEMETRY_HOOK->{$type};
  return logger->log("Dropping a $type captured in $hook_name")
    if $in_hook->{$type};
  if (my $hook = $self->_options->{$hook_name}) {
    local $in_hook->{$type} = !!1;    ## no critic (Variables::ProhibitLocalVars)
    my ($result, $failed) = _call_hook($hook_name, $hook, $telemetry, {}, 'it');
    return $self->_discard_telemetry(CALLBACK_ERROR, $type, $telemetry)
      if $failed;
    return $self->_discard_telemetry(BEFORE_SEND, $type, $telemetry)
      if ref $result ne 'HASH';
    if (defined $result->{attributes} && ref $result->{attributes} ne 'HASH') {
      logger->error(
        "$hook_name returned attributes that are no hash, dropping it");
      return $self->_discard_telemetry(CALLBACK_ERROR, $type, $telemetry);
    }
    $telemetry = $result;
  }

  my $buffer = $self->_buffers->{$type};
  $self->_send_buffer($buffer) if $buffer->add(_serialized($telemetry));
  return;
}

sub _discard_telemetry ($self, $reason, $type, $telemetry) {
  logger->log("A $type was discarded by " . _TELEMETRY_HOOK->{$type});
  my $item
    = Sentry::Envelope::Item->for_batch($type, [_serialized($telemetry)]);
  $self->_record_lost_item($reason, $item);
  return;
}

sub _record_lost_item ($self, $reason, $item) {
  try_catch(
    sub { $self->transport->record_lost_item($reason, $item) },
    sub ($error) { logger->error("Recording a discard failed: $error") }
  );
  return;
}

# A hook may have broken the attributes of what it then dropped
sub _serialized ($telemetry) {
  my $attributes = $telemetry->{attributes};
  return { $telemetry->%*,
    attributes =>
      typed_attributes(ref $attributes eq 'HASH' ? $attributes : {}), };
}

sub _send_buffer ($self, $buffer) {
  my @items = $buffer->take_items or return;
  try_catch(
    sub { $self->_send_items(@items) },
    sub ($error) {
      my %types = map { ($_->type => 1) } @items;
      logger->error(
        "Sending buffered @{[ sort keys %types ]} failed: $error");
      $self->_record_lost_item(INTERNAL_SDK_ERROR, $_) for @items;
    }
  );
  return;
}

# Sends what must not wait for the next request, e.g. when a request has
# ended: the logs and metrics collected. Only the named buffers if any.
sub send_buffered ($self, @names) {
  my $buffers = $self->_buffers;
  @names = grep { $buffers->{$_}->sends_at_request_end } _BUFFERS if !@names;
  for my $name (@names) {
    $self->_send_buffer($buffers->{$name} // die "No buffer $name\n");
  }
  return;
}

# Cheap enough for every pass of a loop: a process serving no requests,
# such as the manager of a preforking server, sends its logs, metrics and
# sessions here instead of at exit. Returns whether anything was sent.
sub send_due ($self, $now = time) {
  my $buffers = $self->_buffers;
  my @due     = grep { $buffers->{$_}->is_due($now) } _BUFFERS;
  $self->_send_buffer($buffers->{$_}) for @due;
  return !!@due;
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
# record_lost_event(sample_rate => 'transaction')
sub record_lost_event ($self, $reason, $category, $quantity = 1) {
  try_catch(
    sub { $self->transport->record_lost_event($reason, $category, $quantity) },
    sub ($error) { logger->error("Recording a discard failed: $error") }
  );
  return;
}

# A transaction counts with its spans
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
  $self->_send_buffer($self->_buffers->{$_}) for _BUFFERS;
  return $self->transport->flush($timeout
      // $self->_options->{shutdown_timeout});
}

# Like flush, but the client captures nothing afterwards: the session of
# the program ends
sub close ($self, $timeout = undef) {
  $self->end_application_session;
  my $flushed = $self->flush($timeout);
  $self->_closed(1);
  return $flushed;
}

# A release health session on $scope, the isolation scope of the program
# (mode application) or a request (mode request). Sessions belong to a
# release: undef without one.
sub start_session ($self, $scope, $mode = APPLICATION) {
  return undef if $self->_closed;
  my $options = $self->_options;
  return undef if !defined $options->{release};

  my $session = Sentry::Session->start(
    mode        => $mode,
    release     => $options->{release},
    environment => $options->{environment} // 'production',
    user        => $scope->user,
  );
  if ($mode eq APPLICATION) {
    $self->end_application_session;
    $self->_application_session($session);
  }
  $scope->session($session);
  return $session;
}

# Initializing again with the same release and environment (e.g. by a
# framework plugin after the application) continues the session of the
# program. Otherwise the previous client ends it when it is closed: the
# attributes of a session must not change.
sub continue_application_session ($self, $scope, $previous) {
  my $session = $previous->isa(__PACKAGE__) && $previous->_application_session;
  my $options = $self->_options;
  if ( $session
    && !$session->is_ended
    && $session->belongs_to_this_process
    && defined $options->{release}
    && $session->release eq $options->{release}
    && $session->environment eq ($options->{environment} // 'production')) {
    $previous->_application_session(undef);
    $self->_application_session($session);
    $scope->session($session);
    return $session;
  }

  $scope->session(undef);
  return $self->start_session($scope);
}

sub end_session ($self, $session, $status = undef) {
  $session->end($status);
  $self->capture_session($session);
  return;
}

# Ends the session of the program, see Sentry::SDK->end_session
sub end_application_session ($self, $status = undef) {
  my $session = $self->_application_session // return;
  $self->_application_session(undef);
  $self->end_session($session, $status);
  return;
}

# Ended sessions wait to be sent with others, at most a minute
sub capture_session ($self, $session) {
  return if $self->_closed || !$session->belongs_to_this_process;

  # A program serving requests has no session of its own, see
  # https://develop.sentry.dev/sdk/telemetry/sessions/#server-mode
  return logger->log('Not sending the session of a web application')
    if $session->mode eq APPLICATION && Sentry::Runtime->is_web_application;

  # At exit, e.g. a request a FastCGI loop left unfinished, which an END
  # block running after the flush of Sentry::SDK ends
  my $buffer = $self->_buffers->{sessions};
  $self->_send_buffer($buffer)
    if $buffer->add($session) || ${^GLOBAL_PHASE} eq 'END';
  return;
}

sub _send_items ($self, @items) {
  while (my @batch = splice @items, 0, _MAX_ITEMS_PER_ENVELOPE) {
    $self->transport->send_envelope(
      Sentry::Envelope->for_items($self->_dsn, $self->_sdk, @batch));
  }
  return;
}

# Returns the id of the check-in (a Sentry::CheckIn), or undef if it was
# not sent. Check-ins pass no hooks: before_send is for errors (see
# https://develop.sentry.dev/sdk/telemetry/check-ins/).
sub capture_check_in ($self, $check_in) {
  return undef if $self->_closed;
  my $options = $self->_options;
  $self->_send_items(Sentry::Envelope::Item->new(
    type    => 'check_in',
    payload => $check_in->to_payload(
      release     => $options->{release},
      environment => $options->{environment} // 'production',
    ),
  ));
  return $check_in->check_in_id;
}

# Spec of release health: errors dropped by sampling or rate limits count,
# those dropped by ignore_errors, event processors and before_send don't
sub _count_for_session ($event, $scope, %how) {
  my $session = $scope && $scope->session or return;
  $session->record_event($event, %how);
  return;
}

# The parts of the event filled with arbitrary data by the application or
# integrations must not break serialization or bloat the event, e.g. SQL
# statements of breadcrumbs and spans or header values
sub _normalize_event ($self, $event) {
  my $normalizer = $self->_normalizer;
  my %normalized = $event->%*;

  for my $key (qw(contexts extra logentry request user)) {
    $normalized{$key} = $normalizer->normalize($normalized{$key})
      if defined $normalized{$key};
  }

  # Each item on its own: the depth limit is meant for the data inside
  for my $key (qw(breadcrumbs spans)) {
    $normalized{$key} = [map { $normalizer->normalize($_) } $event->{$key}->@*]
      if ref $event->{$key} eq 'ARRAY';
  }

  # Not the application's data, but the envelope header's
  my $sampling_context = _trace_context($event)->{dynamic_sampling_context};
  my $trace            = _trace_context(\%normalized);
  $trace->{dynamic_sampling_context} = $sampling_context
    if ref $sampling_context eq 'HASH'
    && exists $trace->{dynamic_sampling_context};

  return \%normalized;
}

# One per event, log or metric: the budget is shared by its parts
sub _normalizer ($self) {
  my $options = $self->_options;
  return Sentry::Normalizer->new(
    depth            => $options->{normalize_depth},
    max_breadth      => $options->{normalize_max_breadth},
    max_value_length => $options->{max_value_length},
    node_budget      => _MAX_EVENT_NODES,
  );
}

sub _trace_context ($event) {
  my $contexts = $event->{contexts};
  my $trace    = ref $contexts eq 'HASH' && $contexts->{trace};
  return ref $trace eq 'HASH' ? $trace : {};
}

# Those of the event, of its spans and of a transaction's own span (in its
# trace context). Copies: the callbacks may have returned data of others.
sub _with_normalized_tags ($event) {
  my %event = $event->%*;
  $event{tags}  = _normalize_tags($event{tags}) if ref $event{tags} eq 'HASH';
  $event{spans} = [map { _span_with_normalized_tags($_) } $event{spans}->@*]
    if ref $event{spans} eq 'ARRAY';
  my $trace = _trace_context(\%event);
  $event{contexts}
    = { $event{contexts}->%*, trace => _span_with_normalized_tags($trace) }
    if ref $trace->{tags} eq 'HASH';
  return \%event;
}

sub _span_with_normalized_tags ($span) {
  return $span if ref $span ne 'HASH' || ref $span->{tags} ne 'HASH';
  return { $span->%*, tags => _normalize_tags($span->{tags}) };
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

  $event->{environment} //= $options->{environment} // 'production';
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

# A copy: the sdk data of the event comes from the options. Like the
# official SDKs, only integrations that instrument something are listed.
sub _apply_integrations_metadata ($self, $event) {
  my @integrations
    = grep { !$_->can('is_active') || $_->is_active } $self->integrations->@*;
  $event->{sdk} = {
    ($event->{sdk} // {})->%*,
    (@integrations ? (integrations => [map { ref $_ } @integrations]) : ()),
  };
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
    sdk       => ($self->_options->{_metadata} // {})->{sdk},
    platform  => 'perl',
    event_id  => $event->{event_id}  // ($hint // {})->{event_id} // uuid4(),
    timestamp => $event->{timestamp} // time,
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
  $self->_collect_attachments($hint, $final_scope)
    if ($event->{type} // '') ne 'transaction';

  # Event processors of the scope get the finished event, so this comes last
  my $result = \%prepared;
  $result = $final_scope->apply_to_event(\%prepared, $hint) if $final_scope;

  return undef if !$result;
  my $normalized = $self->_normalize_event($result);
  my $scrubber   = $self->_event_scrubber($final_scope);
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

# The application's scrubber, none if it turned scrubbing off, else one of
# the options. Not kept: tests and update_callbacks replace the options.
sub _event_scrubber ($self, $scope) {
  my $scrubber = $self->_options->{event_scrubber};
  return $scrubber // Sentry::DataScrubber->from_options($self->_options,
    _session_cookie($scope));
}

# The session cookie of the request being served (e.g. Mojolicious'), which
# the application may put anywhere, like the names of the denylist
sub _session_cookie ($scope) {
  my $request = $scope   && $scope->request;
  my $data    = $request && $request->data;
  return $data ? grep {defined} $data->session_cookie : ();
}

use constant _BEFORE_SEND_OF_TYPE => {
  ''          => 'before_send',
  feedback    => 'before_send_feedback',
  transaction => 'before_send_transaction',
};

sub _process_event ($self, $event, $hint, $scope, %how) {
  my $options        = $self->_options;
  my $type           = $event->{type} // '';
  my $is_transaction = $type eq 'transaction';
  my $is_feedback    = $type eq 'feedback';

  # Like sentry-python: ignored errors and transactions count as dropped by
  # an event processor. Feedback is neither sampled nor filtered.
  if ($is_transaction) {
    return $self->_discard(EVENT_PROCESSOR, 'ignore_transactions', $event)
      if $self->_is_ignored_transaction($event);
  } elsif (!$is_feedback) {
    return $self->_discard(EVENT_PROCESSOR, 'ignore_errors', $event)
      if $self->_is_ignored_error($event, $hint);
    if (random() >= $options->{sample_rate}) {
      _count_for_session($event, $scope, %how);
      return $self->_discard(SAMPLE_RATE, 'sample_rate', $event);
    }
  }

  my $prepared = $self->_prepare_event($event, $scope, $hint)
    // return $self->_discard(EVENT_PROCESSOR, 'an event processor', $event);

  my $callback_name = _BEFORE_SEND_OF_TYPE->{$type} // 'before_send';

  # Deprecated 1.x behaviour, see before_send in Sentry::SDK
  $callback_name = 'before_send'
    if $is_transaction && !$options->{before_send_transaction};
  if (my $callback = $options->{$callback_name}) {
    my $spans = _span_count($prepared);
    my ($result, $failed)
      = _call_hook($callback_name, $callback, $prepared, $hint);
    return $self->_discard(CALLBACK_ERROR, $callback_name, $prepared)
      if $failed;
    return $self->_discard(BEFORE_SEND, $callback_name, $prepared)
      if !defined $result;

    # Spans removed by the callback were dropped, too
    $self->record_lost_event(BEFORE_SEND, span => $spans - _span_count($result))
      if $spans > _span_count($result);
    $prepared = $result;
  }

  # After the callbacks, which often set tags
  $prepared = _with_normalized_tags($prepared);
  $prepared = $self->_grouped_by_context_line($prepared);

  _count_for_session($prepared, $scope, %how)
    if !$is_transaction && !$is_feedback;

  $self->_send_event(_extract_sampling_context($prepared),
    $hint->{attachments});

  return $prepared->{event_id};
}

sub _span_count ($event) {
  my $spans = ref $event eq 'HASH' && $event->{spans};
  return ref $spans eq 'ARRAY' ? scalar $spans->@* : 0;
}

# Errors of the application's code must name it, or they look like SDK
# bugs. Returns the result and whether the hook failed.
sub _call_hook ($name, $hook, $data, $hint, $what = 'the event') {
  return try_catch(
    sub { (scalar $hook->($data, $hint), 0) },
    sub ($error) {
      logger->error("$name failed, dropping $what: $error");
      return (undef, 1);
    }
  );
}

# Dropping events on purpose is no error, but it is counted
sub _discard ($self, $reason, $by, $event) {
  logger->log("Event discarded by $by");
  $self->_record_discard($reason, $event);
  return undef;
}

# The captured exception is the last value; those before it are its causes
sub _is_ignored_error ($self, $event, $hint) {
  _first_exception($event) or return 0;
  my $exception = $event->{exception}{values}[-1];
  my $original  = $hint->{original_exception};
  my @ignored   = $self->_options->{ignore_errors}->@*;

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
  } grep { ref ne 'Regexp' } @ignored;

  my @patterns = grep { ref eq 'Regexp' } @ignored;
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

sub _is_ignored_transaction ($self, $event) {
  my $name = $event->{transaction} // return 0;
  return any { $name =~ $_ } $self->_options->{ignore_transactions}->@*;
}

# Transactions always have their (maybe empty) list of spans
sub _send_event ($self, $event, $sampling_context, $attachments) {
  my $sent = without_empty($event);
  $sent->{spans} = $event->{spans} if ref $event->{spans} eq 'ARRAY';

  # before_send may have added attachments as hashes, too
  my $max_size = $self->_options->{max_attachment_size};
  my @items    = grep {defined}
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

=head2 transport, integrations, setup_integrations, update_callbacks

The transport and the integrations of the client, installing the
integrations, and replacing the callback options (L<Sentry::SDK/"before_send">
etc.) of a persistent process per request.

=head2 local_variables

What takes the variables of the frames of thrown exceptions (a
L<Sentry::Stacktrace::LocalVariables>), C<undef> if
L<Sentry::SDK/"include_local_variables"> is off.

=head2 should_propagate_trace, org_id, is_tracing_enabled, dynamic_sampling_context

What distributed tracing needs of the options, see
L<Sentry::SDK/"DISTRIBUTED TRACING">.

=head2 downsample_factor

While the transport is unhealthy, transactions are sampled with their rate
divided by 2 to the power of this, see
L<Sentry::SDK/"enable_backpressure_handling">. 0 while tracing is
disabled.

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
waited long enough (5 seconds for logs and metrics, 60 for ended sessions).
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

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::Client::NoOp>, L<Sentry::Transport>

=cut
