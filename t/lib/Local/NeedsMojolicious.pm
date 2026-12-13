package Local::NeedsMojolicious;
use Sentry::Internal::Base;

use Test::More ();

# Tests of the Mojolicious parts: `use` it before Mojo modules. Mojolicious
# is optional, so they are skipped without it.
sub import($class) {
  Test::More::plan(skip_all => 'Mojolicious is not installed') unless eval {
    require Mojolicious;
    1;
  };
  return;
}

1;
