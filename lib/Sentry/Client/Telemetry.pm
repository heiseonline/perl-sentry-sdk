package Sentry::Client::Telemetry;
use Sentry::Base -base;

use Sentry::Attributes               qw(typed_attributes);
use Sentry::Clock                    ();
use Sentry::DataScrubber             ();
use Sentry::Envelope::Item           ();
use Sentry::Hook                     qw(call_hook);
use Sentry::JSON                     qw(false true);
use Sentry::Logger                   qw(logger);
use Sentry::Normalizer               ();
use Sentry::Scope                    ();
use Sentry::Scope::Attributes        ();
use Sentry::Transport::ClientReports qw(BEFORE_SEND CALLBACK_ERROR);
use Sentry::Util                     qw(is_finite_number);

# Logs and metrics, see https://develop.sentry.dev/sdk/telemetry/logs/ and
# https://develop.sentry.dev/sdk/telemetry/metrics/: what sentry-python's
# client does in _capture_log and _capture_metric before its batchers take
# over. Unlike events, they take only the attributes, the trace, the span,
# the user and the request of the scope.

# The client's options (read-only), its Sentry::Client::Sender and
# Sentry::Client::Buffers
has options => sub { die 'options is required' };
has [qw(sender buffers)];

# sentry.timestamp.sequence of the metrics: their order within a
# timestamp, counted from the init
has _metric_sequence => 0;

# The item types whose before_send hook is running
has _in_hook => sub { {} };

use constant _SEVERITY_NUMBERS =>
  { trace => 1, debug => 5, info => 9, warn => 13, error => 17, fatal => 21 };

use constant _METRIC_TYPES =>
  { map { ($_ => 1) } qw(counter gauge distribution) };

use constant _HOOK =>
  { log => 'before_send_log', trace_metric => 'before_send_metric' };

sub capture_log ($self, $log, $scope = undef) {
  my $level  = $log->{level} // '';
  my $number = _SEVERITY_NUMBERS->{$level};
  return logger->warn("Dropping a log of unknown level '$level'") if !$number;
  return logger->warn('Dropping a log without body') if !defined $log->{body};

  my ($attributes, $body)
    = _scrubbed($self->options, $scope, _with_scope_attributes($scope, $log),
      "$log->{body}");
  $self->_buffer(
    log => {
      timestamp       => $log->{timestamp} // Sentry::Clock::now(),
      level           => $level,
      severity_number => $number,
      body            => $body,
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
  return logger->warn(sprintf q{Dropping the metric '%s': %s}, $name // '',
    $problem)
    if defined $problem;

  my ($attributes)
    = _scrubbed($self->options, $scope,
      _with_scope_attributes($scope, $metric));
  my $sequence = $self->_metric_sequence;
  $self->_metric_sequence($sequence + 1);
  $self->_buffer(
    trace_metric => {
      timestamp => $metric->{timestamp} // Sentry::Clock::now(),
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
# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-scrubbing
sub _default_attributes ($self, $scope) {
  my $options    = $self->options;
  my $sdk        = $self->sender->sdk // {};
  my $user       = ($scope && $scope->user) || {};
  my $request    = $scope && $scope->request;
  my %attributes = (
    'sentry.sdk.name'     => $sdk->{name},
    'sentry.sdk.version'  => $sdk->{version},
    'sentry.environment'  => $options->{environment},
    'sentry.release'      => $options->{release},
    'sentry.is_localhost' => $request
      && $request->is_localhost ? true : false,
    'server.address' => $options->{server_name},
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
  return ($scope ? $scope->attributes : Sentry::Scope::Attributes->new)
    ->with($telemetry->{attributes});
}

# Attributes are the application's: sent as given, as the spec demands
# (https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-scrubbing),
# but normalized like event data first: cycles would never end, objects
# (e.g. URIs) are sent as their string or TO_JSON data. The parameters of
# a log template and the body formatted with them (or the body without)
# are scrubbed by the event scrubber in effect, as the logentry of an
# event; the template is not
# (https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization).
sub _scrubbed ($options, $scope, $attributes, $body = undef) {
  my $normalizer = Sentry::Normalizer->for_event($options);
  my %normalized = ref $attributes eq 'HASH' ? $attributes->%* : ();
  $_ = $normalizer->normalize($_) for grep {ref} values %normalized;
  return (\%normalized, $body) if !defined $body;
  my $scrubber
    = Sentry::DataScrubber->in_effect($options,
      $scope ? $scope->session_cookie : ())
    or return (\%normalized, $body);

  my @parameters = _parameters(\%normalized);
  my $scrubbed   = $scrubber->event({
    logentry => {
      formatted => $body,
      @parameters
      ? (
        message => $normalized{'sentry.message.template'},
        params  => [@normalized{@parameters}]
        )
      : (),
    }
  });
  my $logentry = ref $scrubbed eq 'HASH' && $scrubbed->{logentry};
  return (\%normalized, $body) if ref $logentry ne 'HASH';
  my $params = $logentry->{params};
  @normalized{@parameters} = $params->@[0 .. $#parameters]
    if ref $params eq 'ARRAY';
  return (\%normalized, $logentry->{formatted} // $body);
}

# The names of the attributes of a template's parameters, by position.
# Sentry::Logs names them so; named ones (sentry.message.parameter.user_id)
# are the application's own attributes, sent as given.
sub _parameters ($attributes) {
  my %position
    = map { /\Asentry\.message\.parameter\.(\d+)\z/ ? ($_ => $1) : () }
    keys $attributes->%*;
  my @names = sort { $position{$a} <=> $position{$b} } keys %position;
  return @names;
}

# The hook sees attributes as they were given; they are typed after it.
# A hook logging through the SDK would log again and again: what it logs
# is dropped, as in sentry-python. A metric recorded in before_send_log is
# no recursion and is sent.
sub _buffer ($self, $type, $telemetry) {
  my $in_hook   = $self->_in_hook;
  my $hook_name = _HOOK->{$type};
  return logger->log("Dropping a $type captured in $hook_name")
    if $in_hook->{$type};
  if (my $hook = $self->options->{$hook_name}) {
    local $in_hook->{$type} = !!1;    ## no critic (Variables::ProhibitLocalVars)
    my ($result, $failed) = call_hook($hook_name, $hook, $telemetry, {}, 'it');
    return $self->_discard(CALLBACK_ERROR, $type, $telemetry) if $failed;
    return $self->_discard(BEFORE_SEND,    $type, $telemetry)
      if ref $result ne 'HASH';
    if (defined $result->{attributes} && ref $result->{attributes} ne 'HASH') {
      logger->error(
        "$hook_name returned attributes that are no hash, dropping it");
      return $self->_discard(CALLBACK_ERROR, $type, $telemetry);
    }
    $telemetry = $result;
  }

  $self->buffers->add($type => _serialized($telemetry));
  return;
}

sub _discard ($self, $reason, $type, $telemetry) {
  logger->log("A $type was discarded by " . _HOOK->{$type});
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

Sentry::Client::Telemetry - Internal: the logs and metrics of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs
L<Sentry::Client/"capture_log, capture_metric">: validates a log or metric
value, adds the default attributes and the trace of the scope, scrubs the
body of a log and the parameters of its template, passes it to
L<Sentry::SDK/"before_send_log"> or L<Sentry::SDK/"before_send_metric">
and puts it into the client's buffer (see L<Sentry::Client::Buffers>).

=cut
