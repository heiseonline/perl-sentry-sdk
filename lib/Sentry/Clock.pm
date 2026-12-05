package Sentry::Clock;
use Sentry::Base;

use Scalar::Util qw(weaken);
use Time::HiRes  ();

# The clocks of the SDK, as in sentry-python: the wall clock for the
# timestamps Sentry shows, a monotonic one for durations, intervals and
# deadlines, which NTP or an administrator setting the time would
# otherwise stretch, shrink or reverse.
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

# The prototypes let `Sentry::Clock::now - $start` parse as a subtraction
sub now : prototype() () {
  return $Source ? $Source->now : Time::HiRes::time();
}

sub monotonic : prototype() () {
  return $Source->monotonic if $Source;
  return
    defined _MONOTONIC
    ? Time::HiRes::clock_gettime(_MONOTONIC)
    : Time::HiRes::time();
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

Sentry::Clock - Internal: the clocks of the SDK

=head1 SYNOPSIS

  use Sentry::Clock ();

  my $timestamp = Sentry::Clock::now();          # epoch seconds
  my $started   = Sentry::Clock::monotonic();
  ...
  my $duration  = Sentry::Clock::monotonic() - $started;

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
the system's time is set: for durations, intervals and deadlines. The wall
clock on systems without C<CLOCK_MONOTONIC>.

=head2 source

The source L</use_source> made the SDK's clocks, C<undef> for the system's.

=head2 use_source

  my $previous = Sentry::Clock::use_source($clock);

Makes C<< $clock->now >> and C<< $clock->monotonic >> the clocks of the SDK,
C<undef> the system's again; returns the previous source. The source is
held weakly: once it is freed, the system's clocks are back.

=cut
