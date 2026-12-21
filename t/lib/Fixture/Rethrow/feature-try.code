# Fixture of t/stacktrace-rethrow.t, evaluated as a string: the test
# asserts its lines literally; change both together.
use feature 'try';
no warnings 'experimental::try';
try {
  try { die "nested\n" }
  catch ($e) { die $e }
}
catch ($e) { die $e }
