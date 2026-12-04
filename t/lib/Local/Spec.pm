package Local::Spec;
use Sentry::Base;

use Local::Hermetic;
use Test::Spec ();

# The preamble of the spec tests, internal to them. Test::Spec turns on all
# warnings in its caller, so Sentry::Base comes after it, to turn off those
# about signatures again (experimental before perl 5.36). Test::Spec
# exports to the package calling its import, hence the eval in the test's
# package; the pragmas reach the test's code as it is still compiling.
sub import ($class) {
  my $target = caller;
  eval "package $target; Test::Spec->import; 1"    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    or die $@;
  Sentry::Base->import;
  return;
}

1;
