package Fixture::Instrumentation;
use Sentry::Internal::Base;

# Fixture of t/instrumentation.t: the test asserts its lines literally;
# change both together. Application code calling instrumented code.

sub in_span ($instrumentation, $span_context) {
  return $instrumentation->in_span($span_context, sub ($) {1});
}

sub fetch ($remote) {
  return $remote->fetch;
}

1;
