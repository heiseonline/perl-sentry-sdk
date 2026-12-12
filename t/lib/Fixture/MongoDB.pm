package Fixture::MongoDB;
use Sentry::Internal::Base;

# Fixture of t/integration-mongodb.t: the test asserts its lines literally;
# change both together.

# Where the driver hands the outcome of a command to the monitoring
# callback: the code query source names
sub report_outcome ($callback, $outcome) {
  return $callback->($outcome);
}

1;
