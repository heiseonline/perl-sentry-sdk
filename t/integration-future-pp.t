use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# The tests of integration-future.t with Future::PP, which Future uses
# unless Future::XS is installed
BEGIN {
  $ENV{PERL_FUTURE_NO_XS} = 1;
}

do "$FindBin::RealBin/integration-future.t" or die $@ || $!;
