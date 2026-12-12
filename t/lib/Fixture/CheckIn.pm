package Fixture::CheckIn;
use Sentry::Internal::Base;

# Fixture of t/check-in.t: the test asserts its lines literally; change
# both together. Calls of the SDK whose warnings and errors name the caller.

use Sentry::SDK;

sub capture_check_in (@args) {
  return Sentry::SDK->capture_check_in(@args);
}

sub monitor (@args) {
  return Sentry::SDK->monitor(@args);
}

1;
