package Fixture::SoapLite;
use Sentry::Internal::Base;

# Fixture of t/integration-soap-lite.t: the test asserts its lines literally; change both
# together.

# Application code calling a SOAP method
sub get_quote ($soap) {
  return $soap->getQuote('ACME');
}

1;
