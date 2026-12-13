use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# The tests of integration-io-async.t with the other built-in loop, created
# before the SDK is initialized
BEGIN {
  eval {
    require IO::Async::Loop::Select;
    1;
  } or plan skip_all => 'IO::Async not installed';
  IO::Async::Loop::Select->new;
}

do "$FindBin::RealBin/integration-io-async.t" or die $@ || $!;
