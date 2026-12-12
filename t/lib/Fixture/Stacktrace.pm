package Fixture::Stacktrace;
use Sentry::Internal::Base;

# Fixture of t/stacktrace.t: the test asserts its lines literally; change
# both together.

use Sentry::Internal::Stacktrace;

sub inner_sub { return Sentry::Internal::Stacktrace->from_caller }
sub outer_sub { return inner_sub() }

# A stack taken in an eval block
sub from_caller_in_eval {
  return eval { Sentry::Internal::Stacktrace->from_caller };
}

sub calls_from_caller_in_eval { return from_caller_in_eval() }

1;
