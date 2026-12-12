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

# A new anonymous subroutine (a closure) with a statement on line 22
sub anonymous () {
  my $value = 1;
  return sub {$value};
}

# Two anonymous subroutines on line 27
sub two_anonymous () {
  return (sub {1}, sub {2});
}

1;
