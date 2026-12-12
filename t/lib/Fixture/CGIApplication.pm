package Fixture::CGIApplication;
use Sentry::Internal::Base;

# Fixture of t/integration-cgi-application.t: the test asserts its lines literally; change both
# together.

# Application code calling serve of a CGI::Application subclass, which
# calls run
sub serve ($class) {
  return $class->serve;
}

1;
