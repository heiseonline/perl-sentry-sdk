package Local::Spec;
use Mojo::Base -strict, -signatures;

use Import::Into;
use Test::Spec ();

# The preamble of the spec tests, internal to them. Test::Spec turns on all
# warnings in its caller, so Mojo::Base comes after it, to turn off those
# about signatures again (experimental before perl 5.36).
sub import ($class) {
  my $target = caller;
  Test::Spec->import::into($target);
  Mojo::Base->import::into($target, -strict, -signatures);
  return;
}

1;
