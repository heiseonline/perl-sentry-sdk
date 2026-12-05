package Local::LinearTime;
use Sentry::Base;

use Exporter   qw(import);
use List::Util qw(min);
use Test::More ();
use Time::HiRes;

our @EXPORT_OK = qw(linear_ok);

# Whether code takes time linear in the size of its input, as a test: the
# input grown by _GROWTH must not take more than _MAX_RATIO times as long.
# Linear code takes about 4 times as long, quadratic code (e.g. a
# backtracking regex) about 16 times. Unlike an absolute budget, the ratio
# does not depend on the speed of the machine; CPU time, not wall time,
# does not depend on a parallel run either. The fastest of several runs
# counts, against the noise of a busy machine.

use constant { _GROWTH => 4, _MAX_RATIO => 8, _RUNS => 5, };

# Without a CPU clock (e.g. on Windows), times() counts in steps of 10 ms or
# more. The code is repeated until it takes long enough for the clock.
my $Cpu_clock   = eval { Time::HiRes::CLOCK_PROCESS_CPUTIME_ID() };
my $Min_seconds = defined $Cpu_clock ? 0.005 : 0.2;

sub _cpu_seconds () {
  return Time::HiRes::clock_gettime($Cpu_clock) if defined $Cpu_clock;
  my ($user, $system) = times;
  return $user + $system;
}

sub _seconds ($code, $repetitions) {
  my $start = _cpu_seconds();
  $code->() for 1 .. $repetitions;
  return _cpu_seconds() - $start;
}

# $code_for->($size) returns the code to time for an input of that size,
# which the test makes beforehand: its making is not timed
sub linear_ok ($code_for, $size, $name = 'takes linear time') {
  my ($small, $large) = map { $code_for->($_) } $size, _GROWTH * $size;

  my $repetitions = 1;
  $repetitions *= 2 while _seconds($small, $repetitions) < $Min_seconds;

  my (@small, @large);
  for (1 .. _RUNS) {
    push @small, _seconds($small, $repetitions);
    push @large, _seconds($large, $repetitions);
  }
  my $ratio = min(@large) / min(@small);

  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return Test::More::ok($ratio < _MAX_RATIO, $name)
    || Test::More::diag(sprintf '%d times the input took %.1f times as long',
      _GROWTH, $ratio);
}

1;
