use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Reentrancy qw(enter);
use Sentry::Internal::Try qw(try_catch);

describe 'Sentry::Internal::Reentrancy::enter' => sub {
  my $flag;
  my @calls;
  my $record;
  $record = sub ($depth) {
    my $recording = enter(\$flag) // return push @calls, "$depth: skipped";
    push @calls, "$depth: recorded";
    $record->($depth + 1);
    return;
  };

  before each => sub { ($flag, @calls) = () };

  it 'does not run the code again while it runs' => sub {
    $record->(1);
    is_deeply [\@calls, $flag], [['1: recorded', '2: skipped'], !!0];
  };

  it 'clears the flag also when the code dies' => sub {
    my $error = try_catch(
      sub {
        my $guard = enter(\$flag);
        die "dies\n";
      },
      sub ($error) { $error },
    );
    my $after = $flag;
    is_deeply [$error, $after, !!enter(\$flag)], ["dies\n", !!0, !!1];
  };

  it 'keeps the flag for as long as the guard lives' => sub {
    my %state = (guard => enter(\$flag));
    my $inside = $flag;
    delete $state{guard};
    is_deeply [$inside, $flag], [!!1, !!0];
  };
};

runtests;
