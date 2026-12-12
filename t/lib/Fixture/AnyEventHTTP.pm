package Fixture::AnyEventHTTP;
use Sentry::Internal::Base;

# Fixture of t/integration-anyevent-http.t: the test asserts its lines literally; change both
# together.

use AnyEvent::HTTP ();

# Application code sending a request, its response arriving in the loop
sub get ($url, $done) {
  AnyEvent::HTTP::http_get($url, sub (@) { $done->send });
  return;
}

1;
