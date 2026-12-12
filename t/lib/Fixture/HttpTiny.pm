package Fixture::HttpTiny;
use Sentry::Internal::Base;

# Fixture of t/integration-http-tiny.t: the test asserts its lines
# literally; change both together.

use HTTP::Tiny ();

# Application code sending a request, from an anonymous sub
sub get ($url) {
  my $send = sub { HTTP::Tiny->new->get($url) };
  return $send->();
}

# Application code calling request without a URL
sub request_without_url () {
  return HTTP::Tiny->new->request('GET');
}

1;
