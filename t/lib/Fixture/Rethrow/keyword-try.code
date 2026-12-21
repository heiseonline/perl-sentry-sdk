# Fixture of t/stacktrace-rethrow.t, evaluated as a string: the test
# asserts its lines literally; change both together.
use Syntax::Keyword::Try;
try {
  try { die "nested\n" }
  catch ($e) { die $e }
}
catch ($e) { die $e }
