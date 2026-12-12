package Fixture::LibXSLT;
use Sentry::Internal::Base;

# Fixture of t/integration-libxslt.t: the test asserts its lines literally; change both
# together.

# Application code transforming a document
sub transform ($stylesheet, $document) {
  return $stylesheet->transform($document);
}

1;
