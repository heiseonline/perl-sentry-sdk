package Fixture::SDK;
use Sentry::Internal::Base;

# Fixture of t/sdk.t: the test asserts its lines literally; change both
# together. A call of init, whose errors name the caller.

use Sentry::SDK;

sub init ($options) {
  return Sentry::SDK->init($options);
}

1;
