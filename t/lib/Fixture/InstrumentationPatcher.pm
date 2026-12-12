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

1;
