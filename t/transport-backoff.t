use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Transport::Backoff;

my $now = 1_000_000;

describe 'Sentry::Transport::Backoff' => sub {
  my $backoff;

  before each => sub {
    $backoff = Sentry::Transport::Backoff->new;
  };

  it 'tolerates one failure, then doubles the delay up to 5 minutes' => sub {
    my @delays;
    my $time = $now;
    for (1 .. 11) {
      push @delays, $backoff->failure($time);
      $time += $delays[-1] // 0;
    }

    is_deeply \@delays, [undef, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300];
  };

  it 'does not count failures while suspended' => sub {
    $backoff->failure($now);
    my @delays = map { $backoff->failure($now) } 1 .. 3;
    my $next   = $backoff->failure($now + 2);

    is_deeply [\@delays, $next], [[2, undef, undef], 4];
  };

  it 'is suspended until the delay is over' => sub {
    $backoff->failure($now) for 1 .. 2;

    is_deeply [
      $backoff->is_suspended($now + 1.9),
      $backoff->is_suspended($now + 2),
      ],
      [!!1, !!0];
  };

  it 'starts over after a success' => sub {
    $backoff->failure($now) for 1 .. 2;
    $backoff->success;

    is_deeply [$backoff->failure($now + 2), $backoff->failure($now + 2)],
      [undef, 2];
  };
};

runtests;
