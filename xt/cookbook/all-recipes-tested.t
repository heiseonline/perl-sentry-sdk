use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::Recipe qw(recipe_names);

# Every recipe of the README has a test of its name that runs it, and every
# test here belongs to a recipe
sub slurp($path) {
  open my $fh, '<', $path or die "Cannot read $path: $!\n";
  local $/;
  return scalar <$fh>;
}

describe 'The recipes of the README' => sub {
  it 'each run by the test of their name' => sub {
    my @names = recipe_names();
    my %tests = map {
      m{([^/]+)\.t\z};
      ($1 => slurp($_));
    }
      grep { !m{/all-recipes-tested\.t\z} }
      glob "$FindBin::RealBin/*.t";

    my @untested = grep {
      my $test = $tests{s{/.*}{}r};
      !defined $test || index($test, "recipe('$_')") < 0;
    } @names;
    is_deeply \@untested, [], 'no recipe without a test';

    my %recipes = map { (s{/.*}{}r => 1) } @names;
    is_deeply [grep { !$recipes{$_} } sort keys %tests],
      [],
      'no test without a recipe';
  };
};

runtests;
