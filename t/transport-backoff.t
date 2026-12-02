# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Sentry::Transport::Backoff;

my $now = 1_000_000;

describe 'Sentry::Transport::Backoff' => sub {
  my $backoff;

  before each => sub {
    $backoff = Sentry::Transport::Backoff->new;
  };

  it 'doubles the delay with every failure up to 5 minutes' => sub {
    my @delays;
    my $time = $now;
    for (1 .. 10) {
      push @delays, $backoff->failure($time);
      $time += $delays[-1];
    }

    is_deeply \@delays, [2, 4, 8, 16, 32, 64, 128, 256, 300, 300];
  };

  it 'counts failures while suspended only once' => sub {
    my @delays = map { $backoff->failure($now) } 1 .. 30;
    my $next   = $backoff->failure($now + 2);

    is_deeply [\@delays, $next], [[2, (undef) x 29], 4];
  };

  it 'is suspended until the delay is over' => sub {
    $backoff->failure($now);

    is_deeply [
      $backoff->is_suspended($now + 1.9),
      $backoff->is_suspended($now + 2),
      ],
      [!!1, !!0];
  };

  it 'starts over after a success' => sub {
    $backoff->failure($now);
    $backoff->success;

    is $backoff->failure($now + 2), 2;
  };
};

runtests;
