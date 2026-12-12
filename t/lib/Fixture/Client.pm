package Fixture::Client;
use Sentry::Internal::Base;

# Fixture of t/client.t: the test asserts its lines literally; change both
# together. Captures whose events carry the place of the capture.

sub capture_message ($client, @args) {
  return $client->capture_message(@args);
}

sub capture_exception ($client, @args) {
  return $client->capture_exception(@args);
}

1;
