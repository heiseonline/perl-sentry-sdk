package Local::Spec;
use Sentry::Base;

use Import::Into;
use Local::Hermetic ();
use Test::Spec      ();

# The preamble of the spec tests, internal to them. Test::Spec turns on all
# warnings in its caller, so Sentry::Base comes after it, to turn off those
# about signatures again (experimental before perl 5.36).
sub import ($class) {
  my $target = caller;
  Test::Spec->import::into($target);
  Sentry::Base->import::into($target);
  return;
}

1;
