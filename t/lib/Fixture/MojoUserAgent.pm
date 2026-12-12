package Fixture::MojoUserAgent;
use Sentry::Internal::Base;

# Fixture of t/integration-mojo-useragent.t: the test asserts its lines literally; change both
# together.

# Application code sending a blocking request
sub get ($ua, $url) {
  return $ua->get($url);
}

# Application code sending a non-blocking request
sub get_non_blocking ($ua, $url, $callback) {
  return $ua->get($url => $callback);
}

1;
