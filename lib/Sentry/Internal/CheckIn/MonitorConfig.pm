package Sentry::Internal::CheckIn::MonitorConfig;
use Sentry::Internal::Base;

use List::Util qw(any);
use POSIX ();
use Sentry::Result ();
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

# Why parse failed, followed by what was wrong (see Sentry::Result's message)
use constant _WITHOUT_CONFIG => 'Sending the check-in without monitor_config';

# Why _whole failed
use constant {
  _NOT_POSITIVE => 'no positive number',
  _TOO_LARGE => 'too large',
};

# The configuration of the given hash, as JSON needs it (numbers as
# numbers), with the problems found. A mistake in a key leaves out that
# key; without valid schedule, which Sentry needs, parsing fails.
sub parse($class, $given) {
  my $parsed = _schedule($given);
  return $parsed if !$parsed->is_ok;
  my $schedule = $parsed->value;

  my %config = $given->%*;
  delete $config{schedule};
  my @problems;
  if ($schedule->{type} eq 'interval') {
    my $value = $schedule->{value};
    my $whole = _whole($value);
    return Sentry::Result->fail(_WITHOUT_CONFIG, 'the interval is too long')
      if !$whole->is_ok;
    $schedule->{value} = $whole->value;
    push @problems, _rounded('the interval', $value, $whole->value);
  }
  my %payload = (schedule => $schedule);

  for my $name (_NUMBERS) {
    my $value = delete $config{$name} // next;
    my $whole = _whole($value);
    if (!$whole->is_ok) {
      push @problems, _ignoring($name, $value, $whole->reason);
      next;
    }
    $payload{$name} = $whole->value;
    push @problems, _rounded($name, $value, $whole->value);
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

  return Sentry::Result->ok(
    bless({ payload => \%payload, problems => \@problems }, $class),
  );
}

sub to_payload($self) {
  return $self->{payload};
}

sub problems($self) {
  return $self->{problems}->@*;
}

sub _schedule($config) {
  return _invalid('monitor_config is a hash reference')
    if ref $config ne 'HASH';
  my $schedule = $config->{schedule};
  return _invalid('monitor_config needs a schedule') if !defined $schedule;
  return _invalid('The schedule is a hash reference')
    if ref $schedule ne 'HASH';
  my %given = $schedule->%*;
  my $type = delete $given{type} // '';

  my %result;
  if ($type eq 'crontab') {
    my $value = delete $given{value};
    return _invalid('A crontab schedule needs a value, e.g. "0 * * * *"')
      if !defined $value || ref $value || $value !~ /\S/;
    %result = (type => $type, value => "$value");
  } elsif ($type eq 'interval') {
    my ($value, $unit) = delete @given{qw(value unit)};
    return _invalid('An interval schedule needs a positive number as value')
      if !_is_positive($value);
    return _invalid(
      'The unit of an interval schedule is one of ' .
        join ', ', _INTERVAL_UNITS,
    ) if !defined $unit || ref $unit || !any { $unit eq $_ } _INTERVAL_UNITS;
    %result = (type => $type, value => $value, unit => $unit);
  } else {
    return _invalid("Invalid schedule type '$type': crontab or interval");
  }

  my @unknown = sort keys %given;
  return _invalid("Unknown schedule keys: @unknown") if @unknown;
  return Sentry::Result->ok(\%result);
}

sub _invalid($problem) {
  return Sentry::Result->fail(_WITHOUT_CONFIG, $problem);
}

# The positive number as whole number
sub _whole($value) {
  return Sentry::Result->fail(_NOT_POSITIVE) if !_is_positive($value);
  return Sentry::Result->fail(_TOO_LARGE) if $value > _MAX_WHOLE;
  return Sentry::Result->ok(int POSIX::ceil($value));
}

sub _rounded($name, $value, $whole) {
  return () if $whole == $value;
  return (
    "monitor_config: $name $value is rounded up to $whole, Sentry takes" .
    ' whole numbers'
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

  my $config = Sentry::Internal::CheckIn::MonitorConfig->parse(\%given);

A L<Sentry::Result>: the configuration of the hash, or, without a valid
schedule, a failure whose message says why. Invalid or unknown keys are
left out, see L</problems>. Numbers are rounded up to whole numbers,
which Sentry takes.

=head2 problems

What is wrong with the hash, as messages to warn with.

=head2 to_payload

The configuration as the check-in sends it.

=cut
