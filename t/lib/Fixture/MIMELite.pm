package Fixture::MIMELite;
use Sentry::Internal::Base;

# Fixture of t/integration-mime-lite.t: the test asserts its lines literally; change both
# together.

# Application code sending by a sendmail command that is not there
sub send_without_sendmail ($message) {
  return $message->send(sendmail => '');
}

1;
