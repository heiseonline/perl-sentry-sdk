package Fixture::MojoIOLoop;
use Sentry::Internal::Base;

# Fixture of t/integration-mojo-ioloop.t: the test asserts its lines
# literally; change both together.

use Mojo::Exception;

# A watcher of the reactor failing with an exception that has frames
sub dies_verbosely (@) {
  die Mojo::Exception->new('verbose')->trace(0)->verbose(1);
}

1;
