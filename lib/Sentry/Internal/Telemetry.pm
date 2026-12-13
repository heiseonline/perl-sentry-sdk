package Sentry::Internal::Telemetry;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type              qw(instance_of);
use Sentry::Internal::Attributes        qw(typed_attributes);
use Sentry::Internal::Clock             ();
use Sentry::Envelope::Item              ();
use Sentry::Internal::Hook              qw(call_hook);
use Sentry::Internal::JSON              qw(false true);
use Sentry::Internal::Logger            qw(logger);
use Sentry::Internal::Normalizer        ();
use Sentry::Scope                       ();
use Sentry::Internal::Scope::Attributes ();
use Sentry::Internal::Transport::ClientReports
  qw(BEFORE_SEND CALLBACK_ERROR IGNORED INVALID);
use Sentry::Internal::Value qw(is_finite_number);

# Logs and metrics, see https://develop.sentry.dev/sdk/telemetry/logs/ and
# https://develop.sentry.dev/sdk/telemetry/metrics/: what the client does
# before its buffers take over. Unlike events, they take only the
# attributes, the trace, the span, the user and the request of the scope.

# The client's options (read-only), its Sentry::Internal::Client::Sender and
# Sentry::Internal::Client::Scheduler
has options   => (required => 1, isa => instance_of('Sentry::Options'));
has sender    => (isa      => instance_of('Sentry::Internal::Client::Sender'));
has scheduler => (isa => instance_of('Sentry::Internal::Client::Scheduler'));

# sentry.timestamp.sequence of the metrics: their order within a
# timestamp, counted from the init
has _metric_sequence => (is => 'rw', default => 0);

# The item types whose before_send hook is running
has _in_hook => (is => 'lazy', default => sub { {} });

use constant _SEVERITY_NUMBERS =>
  { trace => 1, debug => 5, info => 9, warn => 13, error => 17, fatal => 21 };

use constant _METRIC_TYPES =>
  { map { ($_ => 1) } qw(counter gauge distribution) };

use constant _HOOK =>
  { log => 'before_send_log', trace_metric => 'before_send_metric' };

sub capture_log ($self, $log, $scope = undef) {
  my $level  = $log->{level} // '';
  my $number = _SEVERITY_NUMBERS->{$level};
  my $problem
    = !$number              ? "of unknown level '$level'"
    : !defined $log->{body} ? 'without body'
    :                         undef;
  return $self->_drop_invalid(log => $log, "Dropping a log $problem")
    if defined $problem;

  my $attributes
    = _normalized($self->options, _with_scope_attributes($scope, $log));
  $self->_buffer(
    log => {
      timestamp       => $log->{timestamp} // Sentry::Internal::Clock::now(),
      level           => $level,
      severity_number => $number,
      body            => "$log->{body}",
      $self->_trace_fields($scope),
      attributes => { $self->_default_attributes($scope), $attributes->%* },
    }
  );
  return;
}

sub capture_metric ($self, $metric, $scope = undef) {
  my ($type, $name, $value) = $metric->@{qw(type name value)};
  my $problem
    = !_METRIC_TYPES->{ $type // '' } ? "unknown type '@{[ $type // '' ]}'"
    : !defined $name || ref $name || !length $name ? 'no name'
    : !is_finite_number($value)                    ? 'no finite number as value'
    :                                                undef;
  return $self->_drop_invalid(
    trace_metric => $metric,
    sprintf q{Dropping the metric '%s': %s}, $name // '', $problem
  ) if defined $problem;

  my $attributes
    = _normalized($self->options, _with_scope_attributes($scope, $metric));
  my $sequence = $self->_metric_sequence;
  $self->_metric_sequence($sequence + 1);
  $self->_buffer(
    trace_metric => {
      timestamp => $metric->{timestamp} // Sentry::Internal::Clock::now(),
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

# https://develop.sentry.dev/sdk/telemetry/logs/#default-attributes and
# https://develop.sentry.dev/sdk/telemetry/metrics/#default-attributes. The
# user as the application set it, whatever send_default_pii says:
# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing
sub _default_attributes ($self, $scope) {
  my $options    = $self->options;
  my $sdk        = $self->sender->sdk // {};
  my $user       = ($scope && $scope->user) || {};
  my $request    = $scope && $scope->request;
  my %attributes = (
    'sentry.sdk.name'     => $sdk->{name},
    'sentry.sdk.version'  => $sdk->{version},
    'sentry.environment'  => $options->environment,
    'sentry.release'      => $options->release,
    'sentry.is_localhost' => $request
      && $request->is_localhost ? true : false,
    'server.address' => $options->server_name,
    'user.id'        => defined $user->{id} ? "$user->{id}" : undef,
    'user.name'      => $user->{username},
    'user.email'     => $user->{email},
  );
  return
    map { ($_ => $attributes{$_}) }
    grep { defined $attributes{$_} } keys %attributes;
}

# The attributes of the scopes (merged in their order of precedence, see
# Sentry::Scope) and those given, which take precedence; as set, so the
# hooks see them so:
# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#scope-precedence
sub _with_scope_attributes ($scope, $telemetry) {
  return (
    $scope ? $scope->attributes : Sentry::Internal::Scope::Attributes->new)
    ->with($telemetry->{attributes});
}

# The application's: sent as given, as the spec demands
# (https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing);
# logs the SDK's integrations collect were scrubbed when they collected
# them. Normalized like event data: cycles would never end, objects (e.g.
# URIs) are sent as their string or TO_JSON data, strings are cut.
sub _normalized ($options, $attributes) {
  return Sentry::Internal::Normalizer->for_attributes($options)
    ->normalize_attributes($attributes);
}

# The hook sees attributes as they were given; they are typed after it.
# A hook logging through the SDK would log again and again: what it logs
# is dropped. A metric recorded in before_send_log is
# no recursion and is sent.
sub _buffer ($self, $type, $telemetry) {
  my $in_hook   = $self->_in_hook;
  my $hook_name = _HOOK->{$type};
  if ($in_hook->{$type}) {
    logger->log("Dropping a $type captured in $hook_name");
    return $self->_record_lost(IGNORED, $type, $telemetry);
  }
  if (my $hook = $self->options->$hook_name) {
    local $in_hook->{$type} = !!1;    ## no critic (Variables::ProhibitLocalVars)
    my $returned = call_hook($hook_name, $hook, $telemetry, {}, 'it');
    return $self->_discard($returned->reason, $type, $telemetry)
      if !$returned->is_ok;
    my $result = $returned->value;
    return $self->_discard(BEFORE_SEND, $type, $telemetry)
      if ref $result ne 'HASH';
    if (defined $result->{attributes} && ref $result->{attributes} ne 'HASH') {
      logger->error(
        "$hook_name returned attributes that are no hash, dropping it");
      return $self->_discard(CALLBACK_ERROR, $type, $telemetry);
    }
    $telemetry = $result;
  }

  $self->scheduler->add($type => _serialized($telemetry));
  return;
}

sub _discard ($self, $reason, $type, $telemetry) {
  logger->log("A $type was discarded by " . _HOOK->{$type});
  return $self->_record_lost($reason, $type, $telemetry);
}

# Counted with the bytes of what was given: what it is short of (a valid
# level, a finite value) does not make it smaller. Infinities become text,
# as JSON has none.
# Spec: telemetry/client-reports/#log-byte-outcomes
sub _drop_invalid ($self, $type, $given, $warning) {
  logger->warn($warning);
  my %given = map { ($_ => _json_value($given->{$_})) }
    grep { defined $given->{$_} } keys $given->%*;
  $given{attributes} = _normalized($self->options,
    ref $given{attributes} eq 'HASH' ? $given{attributes} : {});
  return $self->_record_lost(INVALID, $type, \%given);
}

sub _json_value ($value) {
  return ref $value || is_finite_number($value) ? $value : "$value";
}

sub _record_lost ($self, $reason, $type, $telemetry) {
  $self->sender->record_lost_item($reason,
    Sentry::Envelope::Item->for_batch($type, [_serialized($telemetry)]));
  return;
}

# A hook may have broken the attributes of what it then dropped
sub _serialized ($telemetry) {
  my $attributes = $telemetry->{attributes};
  return { $telemetry->%*,
    attributes =>
      typed_attributes(ref $attributes eq 'HASH' ? $attributes : {}), };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Telemetry - Internal: the logs and metrics of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs
C<capture_log> and C<capture_metric> of C<Sentry::Internal::Client::Core>: validates a log or metric
value, adds the default attributes and the trace of the scope, normalizes
the attributes (sent as the application set them), passes it to
L<Sentry::SDK/"before_send_log"> or L<Sentry::SDK/"before_send_metric">
and puts it into the client's buffer (see L<Sentry::Internal::Client::Scheduler>).

=cut
