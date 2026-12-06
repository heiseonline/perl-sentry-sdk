use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use B ();
use Sentry::SDK;

# The subroutines of a package that come from elsewhere: imported functions
# are callable as methods, e.g. Sentry::SDK->try_catch
sub foreign_subs ($package) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  my $stash = \%{"${package}::"};
  return [
    sort grep {
      my $code = *{ $stash->{$_} }{CODE};
      $code && B::svref_2object($code)->GV->STASH->NAME ne $package;
    } grep { ref \$stash->{$_} eq 'GLOB' } keys $stash->%*
  ];
}

describe 'Sentry::SDK' => sub {
  it 'has only its own methods' => sub {
    is_deeply [foreign_subs('Sentry::SDK'), \@Sentry::SDK::ISA], [[], []];
  };
};

runtests;
