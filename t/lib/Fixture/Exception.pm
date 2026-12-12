package Fixture::Exception;
use Sentry::Internal::Base;

# Fixture of t/exception.t: the test asserts its lines literally; change
# both together.

use Exporter qw(import);

our @EXPORT_OK = qw(opens_missing_file outer_throw);

sub inner_throw ($class) { $class->throw('thrown') }
sub outer_throw ($class) { inner_throw($class) }

sub opens_missing_file () {
  eval q{use autodie; open my $fh, '<', '/nonexistent/x'; 1} or die $@;
}

# Throws $class here, e.g. one naming the place of its throw
sub throws_here ($class, @arguments) { $class->throw(@arguments) }

1;
