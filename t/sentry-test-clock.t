use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Clock;
use Sentry::SDK;
use Sentry::Test;
use Sentry::Test::Clock;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

sub error_of($code) {
  return eval {
    $code->();
    1;
  }
    ? undef
    : $@ =~ s/ at \S+ line \d+\.\n\z//r;
}

describe 'Sentry::Test::Clock' => sub {
  my $sentry;

  before each => sub {
    $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  };

  after all => sub { Sentry::Test->stop };

  it 'stops the time of what the SDK sends, until advanced' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    my $root = Sentry::SDK->start_span({ name => 'job' });
    Sentry::SDK->add_breadcrumb({ message => 'started' });
    $clock->advance(0.5);
    my $span = Sentry::SDK->start_span({ name => 'query' });
    $clock->advance(0.25);
    $span->end;
    Sentry::SDK->capture_message('done');
    $root->end;
    my $event = $sentry->last_event;

    is_deeply
      [
        $event->{timestamp},
        [map { $_->{timestamp} } $event->{breadcrumbs}{values}->@*],
        [
          map {
            [$_->@{qw(name start_timestamp end_timestamp)}]
          } $sentry->spans->@*,
        ],
      ],
      [
        EPOCH + 0.75,
        [EPOCH],
        [['query', EPOCH + 0.5, EPOCH + 0.75], ['job', EPOCH, EPOCH + 0.75]],
      ];
  };

  it 'sends batches once due, when the test runs what is due' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    Sentry::SDK->logger->info('first');
    Sentry::SDK->metrics->count('jobs');
    my $logs = $sentry; # frozen: reading sends nothing
    my @due = ($clock->run_due, scalar $logs->logs->@*);
    $clock->advance(4.9);
    push @due, $clock->run_due, scalar $logs->logs->@*;
    $clock->advance(0.1);
    push @due,
      $clock->run_due,
      [map { $_->{timestamp} } $logs->logs->@*],
      [map { $_->{timestamp} } $logs->metrics->@*];

    is_deeply \@due, [!!0, 0, !!0, 0, !!1, [EPOCH], [EPOCH]];
  };

  it 'measures check-ins exactly' => sub {
    my $clock = Sentry::Test::Clock->freeze;
    Sentry::SDK->monitor(nightly => sub { $clock->advance(90) });
    Sentry::SDK->monitor(hourly => sub { $clock->advance(0.3) });

    is_deeply [map { $_->{duration} } $sentry->check_ins->@*],
      [undef, 90, undef, 0.3];
  };

  it 'stands still for the monotonic clock as well' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    my @times = (
      Sentry::Internal::Clock::now(),
      Sentry::Internal::Clock::monotonic(),
    );
    $clock->advance(2);

    is_deeply
      [
        @times,
        Sentry::Internal::Clock::now(),
        Sentry::Internal::Clock::monotonic(),
        $clock->now,
        $clock->monotonic,
      ],
      [EPOCH, 0, EPOCH + 2, 2, EPOCH + 2, 2];
  };

  # As NTP stepping the system's time back does
  it 'sets the wall clock alone' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    my $root = Sentry::SDK->start_span({ name => 'job' });
    $clock->advance(2)->set_wall_clock(EPOCH - 3600);
    my $timestamp = Sentry::Internal::Clock::now();
    $root->end;
    my $sent = $sentry->last_root_span;

    is_deeply
      [
        $timestamp,
        Sentry::Internal::Clock::monotonic(),
        $sent->@{qw(start_timestamp end_timestamp)},
        error_of(sub { $clock->set_wall_clock('yesterday') }),
      ],
      [
        EPOCH - 3600,
        2,
        EPOCH,
        EPOCH + 2,
        q{set_wall_clock needs epoch seconds, not 'yesterday'},
      ];
  };

  it 'runs again once unfrozen or freed' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    my @frozen = ($clock->is_frozen, Sentry::Internal::Clock::now());
    $clock->unfreeze;
    my @unfrozen = ($clock->is_frozen, Sentry::Internal::Clock::now() > EPOCH);
    {
      my $freed = Sentry::Test::Clock->freeze(EPOCH);
    }
    my $source = Sentry::Internal::Clock::source();

    is_deeply [@frozen, @unfrozen, $source], [!!1, EPOCH, !!0, !!1, undef];
  };

  it 'is one clock at a time' => sub {
    my $clock = Sentry::Test::Clock->freeze;

    is_deeply [error_of(sub { my $second = Sentry::Test::Clock->freeze })],
      ['The clock is frozen already'];
  };

  it 'refuses what would not work' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    my @errors = map { error_of($_) }
      sub { $clock->advance(-1) },
      sub { $clock->advance('soon') };
    $clock->unfreeze;
    push @errors,
      error_of(sub {
        Sentry::Test::Clock->freeze;
        1;
      });

    is_deeply [\@errors, $clock->now],
      [
        [
          q{advance needs a number of seconds of at least 0, not '-1'},
          q{advance needs a number of seconds of at least 0, not 'soon'},
          'Keep the clock freeze returns: freed, it unfreezes',
        ],
        EPOCH,
      ];
  };

  it 'needs epoch seconds' => sub {
    is_deeply
      [
        map {
          my $epoch = $_;
          error_of(sub { my $clock = Sentry::Test::Clock->freeze($epoch) });
        } 'tomorrow', 'inf',
      ],
      [
        q{freeze needs epoch seconds, not 'tomorrow'},
        q{freeze needs epoch seconds, not 'inf'},
      ];
  };
};

runtests;
