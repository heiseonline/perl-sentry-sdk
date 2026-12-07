use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Test::Clock;
use Sentry::Internal::Transport::Backoff;

describe 'Sentry::Internal::Transport::Backoff' => sub {
  my ($backoff, $clock);

  before each => sub {
    $clock   = Sentry::Test::Clock->freeze(1_000_000);
    $backoff = Sentry::Internal::Transport::Backoff->new;
  };

  after each => sub { $clock->unfreeze };

  it 'tolerates one failure, then doubles the delay up to 5 minutes' => sub {
    my @delays;
    for (1 .. 11) {
      push @delays, $backoff->failure;
      $clock->advance($delays[-1] // 0);
    }

    is_deeply \@delays, [undef, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300];
  };

  it 'does not count failures while suspended' => sub {
    $backoff->failure;
    my @delays = map { $backoff->failure } 1 .. 3;
    $clock->advance(2);

    is_deeply [\@delays, $backoff->failure], [[2, undef, undef], 4];
  };

  it 'is suspended until the delay is over' => sub {
    $backoff->failure for 1 .. 2;
    $clock->advance(1.9);
    my @suspended = ($backoff->is_suspended);
    $clock->advance(0.1);

    is_deeply [@suspended, $backoff->is_suspended], [!!1, !!0];
  };

  # Setting the system's time must neither end the backoff nor prolong it
  it 'keeps to the delay by the monotonic clock' => sub {
    $backoff->failure for 1 .. 2;
    $clock->set_wall_clock(1_000_000 + 3600);
    my @suspended = ($backoff->is_suspended);
    $clock->set_wall_clock(1_000_000 - 3600)->advance(2);

    is_deeply [@suspended, $backoff->is_suspended], [!!1, !!0];
  };

  it 'starts over after a success' => sub {
    $backoff->failure for 1 .. 2;
    $backoff->success;
    $clock->advance(2);

    is_deeply [$backoff->failure, $backoff->failure], [undef, 2];
  };
};

runtests;
