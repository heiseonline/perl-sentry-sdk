package Sentry::Internal::Clock;
use Sentry::Internal::Base;

use POSIX                   ();
use Scalar::Util            qw(blessed weaken);
use Sentry::Internal::Try   qw(try_catch);
use Sentry::Internal::Value qw(is_finite_number);
use Time::HiRes             ();

# The clocks of the SDK: the wall clock for the timestamps Sentry shows, a
# monotonic one for durations, intervals and deadlines (see
# Sentry::Internal::Deadline), which NTP or an administrator setting the
# time would otherwise stretch, shrink or reverse.
#
# Called fully qualified, never imported: Sentry::Test::Clock replaces both
# for the whole process, also in code loaded before it.

# undef: the system's clocks. Held weakly: they are back once the source
# is freed, e.g. a frozen clock of a test that went out of scope.
my $Source;

# A system without a monotonic clock (CLOCK_MONOTONIC) has only the wall
# clock
use constant _MONOTONIC =>
  eval { Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()); 1 }
  ? Time::HiRes::CLOCK_MONOTONIC()
  : undef;

# The prototypes let `Sentry::Internal::Clock::now - $start` parse as a subtraction
sub now : prototype() () {
  return $Source ? $Source->now : Time::HiRes::time();
}

sub monotonic : prototype() () {
  return $Source ? $Source->monotonic : system_monotonic();
}

# Not replaced by a test's clock: deadlines bound how long the application
# really waits, which a frozen clock must not stretch for good
sub system_monotonic : prototype() () {
  return
    defined _MONOTONIC
    ? Time::HiRes::clock_gettime(_MONOTONIC)
    : Time::HiRes::time();
}

use constant _MILLISECONDS_PER_SECOND => 1000;

sub milliseconds ($seconds) { $seconds * _MILLISECONDS_PER_SECOND }

sub seconds_of_milliseconds ($milliseconds) {
  return $milliseconds / _MILLISECONDS_PER_SECOND;
}

# The time of an epoch as Sentry's timestamps write it, in UTC with
# milliseconds
sub rfc3339 ($epoch) {
  my $milliseconds = int(($epoch - int $epoch) * _MILLISECONDS_PER_SECOND);
  return POSIX::strftime('%Y-%m-%dT%H:%M:%S', gmtime $epoch)
    . sprintf('.%03dZ', $milliseconds);
}

# https://develop.sentry.dev/sdk/telemetry/metrics/#metrics-module: the
# language's date and time type, epoch seconds without one. Perl has none
# of its own; DateTime has hires_epoch, Time::Piece and Time::Moment have
# epoch. Numbers as text (e.g. of a database) become numbers: Relay takes
# text only as RFC 3339, which the SDK cannot compute durations with.
sub epoch_of ($timestamp) {
  my $method
    = !blessed $timestamp            ? undef
    : $timestamp->can('hires_epoch') ? 'hires_epoch'
    : $timestamp->can('epoch')       ? 'epoch'
    :                                  return undef;

  # A class of its own may die, recording telemetry must not
  my $epoch
    = defined $method
    ? try_catch(sub { scalar $timestamp->$method }, sub (@) {undef})
    : $timestamp;
  return is_finite_number($epoch) && $epoch >= 0 ? 0+ $epoch : undef;
}

sub source () {
  return $Source;
}

sub use_source ($source) {
  my $previous = $Source;
  $Source = $source;
  weaken $Source if ref $Source;
  return $previous;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Clock - Internal: the clocks of the SDK

=head1 SYNOPSIS

  use Sentry::Internal::Clock ();

  my $timestamp = Sentry::Internal::Clock::now();          # epoch seconds
  my $started   = Sentry::Internal::Clock::monotonic();
  ...
  my $duration  = Sentry::Internal::Clock::monotonic() - $started;

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Tests of
an application use L<Sentry::Test::Clock>, which replaces these clocks.

Code of the SDK calls the functions fully qualified, never imported, so
that a test's clock reaches it wherever and whenever it was loaded.

=head1 FUNCTIONS

=head2 now

The wall clock: seconds since the epoch, with fractions. For the timestamps
of what the SDK sends.

=head2 monotonic

Seconds since an arbitrary point, with fractions, which never jumps when
the system's time is set: for durations and intervals (batches, rate
limits, backoff). The wall clock on systems without C<CLOCK_MONOTONIC>.

=head2 system_monotonic

The system's monotonic clock, also while a test replaced the others: for
L<Sentry::Internal::Deadline>, which bounds how long the SDK waits for Sentry. A
frozen clock must not make it wait for good.

=head2 milliseconds

  my $milliseconds = Sentry::Internal::Clock::milliseconds($seconds);

Seconds as milliseconds.

=head2 seconds_of_milliseconds

  my $seconds = Sentry::Internal::Clock::seconds_of_milliseconds($milliseconds);

Milliseconds as seconds.

=head2 rfc3339

  my $timestamp = Sentry::Internal::Clock::rfc3339($epoch);

An epoch as Sentry's timestamps write it: RFC 3339 in UTC with
milliseconds, e.g. C<2026-01-01T00:00:00.250Z>.

=head2 epoch_of

  my $epoch = Sentry::Internal::Clock::epoch_of($timestamp);

Seconds since the epoch, as number, of a timestamp given as such (also as
text) or as object of L<DateTime>, L<Time::Piece>, L<Time::Moment> or
another class with a C<hires_epoch> or C<epoch> method; C<undef> for anything else, also
times before 1970.

=head2 source

The source L</use_source> made the SDK's clocks, C<undef> for the system's.

=head2 use_source

  my $previous = Sentry::Internal::Clock::use_source($clock);

Makes C<< $clock->now >> and C<< $clock->monotonic >> the clocks of the SDK
(not L</system_monotonic>),
C<undef> the system's again; returns the previous source. The source is
held weakly: once it is freed, the system's clocks are back.

=cut
