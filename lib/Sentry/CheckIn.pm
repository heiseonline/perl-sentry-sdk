package Sentry::CheckIn;
use Sentry::Base -base;

use Exporter               qw(import);
use List::Util             qw(any);
use Sentry::Envelope::Item ();
use Sentry::Util           qw(is_finite_number uuid4);

# https://develop.sentry.dev/sdk/telemetry/check-ins/

use constant { IN_PROGRESS => 'in_progress', OK => 'ok', ERROR => 'error', };

our @EXPORT_OK = qw(IN_PROGRESS OK ERROR);

use constant _STATUSES       => (IN_PROGRESS, OK, ERROR);
use constant _INTERVAL_UNITS => qw(year month week day hour minute);
use constant _CONFIG_NUMBERS =>
  qw(checkin_margin max_runtime failure_issue_threshold recovery_threshold);
use constant _CONFIG_STRINGS => qw(timezone owner);
use constant _ARGUMENTS =>
  qw(check_in_id monitor_slug status duration monitor_config trace_id);

# Without location: Sentry::SDK names its caller
sub _invalid ($reason) {
  die "$reason\n";
}

has check_in_id    => undef;
has monitor_slug   => undef;
has status         => undef;
has duration       => undef;    # seconds
has monitor_config => undef;
has trace_id       => undef;

# Dies with the reason if the arguments do not make a check-in Sentry
# accepts: Sentry::SDK warns, so mistakes show up at the first run, not as
# missing check-ins.
# %args: monitor_slug, status, check_in_id (default: a new one), duration,
# monitor_config, trace_id.
sub new ($class, %args) {
  my %known   = map       { ($_ => 1) } _ARGUMENTS;
  my @unknown = sort grep { !$known{$_} } keys %args;
  _invalid "Unknown check-in arguments: @unknown" if @unknown;

  _invalid 'A check-in needs a monitor_slug'
    if !defined $args{monitor_slug}
    || ref $args{monitor_slug}
    || !length $args{monitor_slug};

  my $status = $args{status} // '';
  _invalid "Invalid check-in status '$status': one of " . join ', ', _STATUSES
    if !any { $status eq $_ } _STATUSES;

  my $id = $args{check_in_id} // uuid4();
  _invalid "Invalid check_in_id '$id': not a UUID"
    if ref $id
    || $id !~ /\A[[:xdigit:]]{8}(?:-?[[:xdigit:]]{4}){3}-?[[:xdigit:]]{12}\z/;

  _invalid 'The duration of a check-in is a number of seconds'
    if defined $args{duration} && !_is_non_negative($args{duration});

  return $class->SUPER::new(
    %args,
    check_in_id => lc($id =~ tr/-//dr),
    defined $args{duration} ? (duration => 0+ $args{duration}) : (),
    defined $args{monitor_config}
    ? (monitor_config => _monitor_config($args{monitor_config}))
    : (),
  );
}

# The configuration Sentry creates or updates the monitor with, as JSON
# needs it: numbers as numbers
sub _monitor_config ($given) {
  _invalid 'monitor_config is a hash reference' if ref $given ne 'HASH';
  my %config = $given->%*;

  my $schedule = delete $config{schedule};
  my %result   = (schedule => _schedule($schedule));

  for my $name (_CONFIG_NUMBERS) {
    my $value = delete $config{$name} // next;
    _invalid "monitor_config $name is a positive integer (minutes or check-ins)"
      if ref $value || $value !~ /\A[1-9]\d*\z/;
    $result{$name} = 0+ $value;
  }
  for my $name (_CONFIG_STRINGS) {
    my $value = delete $config{$name} // next;
    _invalid "monitor_config $name is a string" if ref $value || !length $value;
    $result{$name} = "$value";
  }

  my @unknown = sort keys %config;
  _invalid "Unknown monitor_config keys: @unknown" if @unknown;
  return \%result;
}

sub _schedule ($schedule) {
  _invalid 'monitor_config needs a schedule'  if !defined $schedule;
  _invalid 'The schedule is a hash reference' if ref $schedule ne 'HASH';
  my %given = $schedule->%*;
  my $type  = delete $given{type} // '';

  my %result;
  if ($type eq 'crontab') {
    my $value = delete $given{value};
    _invalid 'A crontab schedule needs a value, e.g. "0 * * * *"'
      if !defined $value || ref $value || $value !~ /\S/;
    %result = (type => $type, value => "$value");
  } elsif ($type eq 'interval') {
    my ($value, $unit) = delete @given{qw(value unit)};
    _invalid 'An interval schedule needs a positive integer value'
      if !defined $value || ref $value || $value !~ /\A[1-9]\d*\z/;
    _invalid 'The unit of an interval schedule is one of ' . join ', ',
      _INTERVAL_UNITS
      if !defined $unit || !any { $unit eq $_ } _INTERVAL_UNITS;
    %result = (type => $type, value => 0+ $value, unit => $unit);
  } else {
    _invalid "Invalid schedule type '$type': crontab or interval";
  }

  my @unknown = sort keys %given;
  _invalid "Unknown schedule keys: @unknown" if @unknown;
  return \%result;
}

sub _is_non_negative ($value) {
  return is_finite_number($value) && $value >= 0;
}

# The check_in item; release and environment are the client's
sub to_payload ($self, %client) {
  my %payload = (
    check_in_id  => $self->check_in_id,
    monitor_slug => "${\ $self->monitor_slug }",
    status       => $self->status,
  );
  $payload{duration} = $self->duration if defined $self->duration;
  $payload{$_} = $client{$_}
    for grep { defined $client{$_} } qw(release environment);
  $payload{monitor_config} = $self->monitor_config if $self->monitor_config;
  $payload{contexts}       = { trace => { trace_id => $self->trace_id } }
    if defined $self->trace_id;
  return \%payload;
}

sub to_envelope_item ($self, %client) {
  return Sentry::Envelope::Item->new(
    type    => 'check_in',
    payload => $self->to_payload(%client),
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::CheckIn - Internal: a check-in of a cron monitor

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<check-in|https://develop.sentry.dev/sdk/telemetry/check-ins/>,
validated when created. See L<Sentry::SDK/"CRON MONITORING">.

=cut
