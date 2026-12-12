package Fixture::InstrumentationPatcher;
use Sentry::Internal::Base;

# Fixture of t/instrumentation-patcher.t: the test asserts its lines
# literally; change both together. Application code using clients.

sub command ($client) {
  return $client->command;
}

sub serve ($client) {
  return $client->serve;
}

# Wrapped XS functions failing and warning in C code
sub floors () {
  return My::Counter::floor();
}

sub sums ($value) {
  return My::Counter::sum($value);
}

# A callback of the application failing inside a wrapped XS function
sub calls_back_failing () {
  return My::Counter::first(sub { die "failed\n" }, 1);
}

# The pragmas in effect in this file: $^H, ${^WARNING_BITS}, %^H
sub pragmas () {
  return _pragmas_of_caller();
}
sub _pragmas_of_caller () { return [(caller 0)[8 .. 10]] }

1;
