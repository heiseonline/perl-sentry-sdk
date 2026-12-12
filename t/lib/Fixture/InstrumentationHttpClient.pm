package Fixture::InstrumentationHttpClient;
use Sentry::Internal::Base;

# Fixture of t/instrumentation-http-client.t: the test asserts its lines
# literally; change both together. Application code sending a request.

sub request ($http, @args) {
  return $http->request(@args);
}

1;
