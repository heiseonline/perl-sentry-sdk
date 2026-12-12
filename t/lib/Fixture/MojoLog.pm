package Fixture::MojoLog;
use Sentry::Internal::Base;

# Fixture of t/integration-mojo-log.t: the test asserts its lines
# literally; change both together.

sub dies () {
  die 'boom';
}

1;
