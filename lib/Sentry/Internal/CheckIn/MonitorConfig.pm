package Sentry::Internal::CheckIn::MonitorConfig;
use Sentry::Internal::Base;

use List::Util qw(any);
use POSIX ();
use Sentry::Internal::Value qw(described is_finite_number);

# https://develop.sentry.dev/sdk/telemetry/check-ins/#monitor-configuration-payload
# and #schedule-config. The spec types the numbers as Number, while Relay
# parses unsigned integers and rejects the whole check-in for anything
# else: fractions are rounded up, to the more lenient margin or schedule.

use constant _INTERVAL_UNITS => qw(year month week day hour minute);
use constant _NUMBERS => qw(
  checkin_margin max_runtime failure_issue_threshold recovery_threshold
);
use constant _STRINGS => qw(timezone owner);

# Larger numbers lose digits, which JSON would write with an exponent
use constant _MAX_WHOLE => 2 ** 53;

# The configuration of the given hash, as JSON needs it (numbers as
# numbers), and the problems found. A mistake in a key leaves out that key;
# without valid schedule, which Sentry needs, the configuration is undef.
sub parse($class, $given) {
  my ($schedule, $problem) = _schedule($given);
  return (undef, "Sending the check-in without monitor_config: $problem")
    if defined $problem;

  my %config = $given->%*;
  delete $config{schedule};
  my @problems;
  if ($schedule->{type} eq 'interval') {
    ($schedule->{value}, @problems) = _whole(
      'the interval',
      $schedule->{value},
    );
    return (
      undef,
      'Sending the check-in without monitor_config: the interval is too long',
    ) if !defined $schedule->{value};
  }
  my %payload = (schedule => $schedule);

  for my $name (_NUMBERS) {
    my $value = delete $config{$name} // next;
    my ($number, @found) = _whole($name, $value);
    push @problems, @found;
    $payload{$name} = $number if defined $number;
  }
  for my $name (_STRINGS) {
    my $value = delete $config{$name} // next;
    if (ref $value || !length $value) {
      push @problems,
        _ignoring($name, $value, ref $value ? 'no string' : 'empty');
      next;
    }
    $payload{$name} = "$value";
  }
  push @problems,
    'monitor_config: ignoring unknown keys ' . join ' ', sort keys %config
    if %config;

  return (bless({ payload => \%payload }, $class), @problems);
}

sub to_payload($self) {
  return $self->{payload};
}

# The schedule, or undef and why it is invalid
sub _schedule($config) {
  return (undef, 'monitor_config is a hash reference') if ref $config ne 'HASH';
  my $schedule = $config->{schedule};
  return (undef, 'monitor_config needs a schedule') if !defined $schedule;
  return (undef, 'The schedule is a hash reference') if ref $schedule ne 'HASH';
  my %given = $schedule->%*;
  my $type = delete $given{type} // '';

  my %result;
  if ($type eq 'crontab') {
    my $value = delete $given{value};
    return (undef, 'A crontab schedule needs a value, e.g. "0 * * * *"')
      if !defined $value || ref $value || $value !~ /\S/;
    %result = (type => $type, value => "$value");
  } elsif ($type eq 'interval') {
    my ($value, $unit) = delete @given{qw(value unit)};
    return (undef, 'An interval schedule needs a positive number as value')
      if !_is_positive($value);
    return (
      undef,
      'The unit of an interval schedule is one of ' .
        join ', ', _INTERVAL_UNITS,
    ) if !defined $unit || ref $unit || !any { $unit eq $_ } _INTERVAL_UNITS;
    %result = (type => $type, value => $value, unit => $unit);
  } else {
    return (undef, "Invalid schedule type '$type': crontab or interval");
  }

  my @unknown = sort keys %given;
  return (undef, "Unknown schedule keys: @unknown") if @unknown;
  return \%result;
}

# The positive number as whole number, and the problems found
sub _whole($name, $value) {
  return (undef, _ignoring($name, $value, 'no positive number'))
    if !_is_positive($value);
  return (undef, _ignoring($name, $value, 'too large')) if $value > _MAX_WHOLE;
  my $whole = int POSIX::ceil($value);
  return (
    $whole,
    $whole == $value
      ? ()
      : "monitor_config: $name $value is rounded up to $whole, Sentry takes" .
        ' whole numbers',
  );
}

sub _is_positive($value) {
  return is_finite_number($value) && $value > 0;
}

sub _ignoring($name, $value, $reason) {
  return "monitor_config: ignoring $name " . described($value) . ", $reason";
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::CheckIn::MonitorConfig - Internal: the monitor configuration of a check-in

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
L<monitor configuration|https://develop.sentry.dev/sdk/telemetry/check-ins/#monitor-configuration-payload>
Sentry creates or updates the monitor with. See
L<Sentry::SDK/"capture_check_in">.

=head1 METHODS

=head2 parse

  my ($config, @problems) = Sentry::Internal::CheckIn::MonitorConfig->parse(\%given);

The configuration of the hash, and what is wrong with it. Invalid or
unknown keys are left out; without a valid schedule, C<$config> is
C<undef>. Numbers are rounded up to whole numbers, which Sentry takes.

=head2 to_payload

The configuration as the check-in sends it.

=cut
