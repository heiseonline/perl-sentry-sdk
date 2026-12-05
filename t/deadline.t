use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Clock;
use Sentry::Deadline;
use Sentry::Test::Clock;

# The system's monotonic clock, set by the examples
my $Now = 1000;
{
  no warnings qw(prototype redefine);
  *Sentry::Clock::system_monotonic = sub : prototype() { return $Now };
}

describe 'Sentry::Deadline' => sub {
  before each => sub { $Now = 1000 };

  it 'counts down the seconds it was given' => sub {
    my $deadline = Sentry::Deadline->after(2.5);
    my @seen     = ([$deadline->remaining, $deadline->has_passed]);
    $Now += 1;
    push @seen, [$deadline->remaining, $deadline->has_passed];
    $Now += 1.5;
    push @seen, [$deadline->remaining, $deadline->has_passed];
    $Now += 1;
    push @seen, [$deadline->remaining, $deadline->has_passed];

    is_deeply \@seen, [[2.5, !!0], [1.5, !!0], [0, !!1], [0, !!1]];
  };

  # The application must not wait for good because a test froze the time
  it 'runs on while the clock of a test is frozen' => sub {
    my $clock    = Sentry::Test::Clock->freeze(1_767_225_600);
    my $deadline = Sentry::Deadline->after(1);
    $Now += 1;

    is_deeply [$deadline->has_passed], [!!1];
  };

  it 'is extended by seconds' => sub {
    my $deadline = Sentry::Deadline->after(1);
    $Now += 5;
    my $extended = $deadline->extended_by(10);

    is_deeply [$deadline->has_passed, $extended->remaining], [!!1, 6];
  };

  it 'is the earliest of several, leaving out none' => sub {
    my ($late, $early)
      = (Sentry::Deadline->after(5), Sentry::Deadline->after(1));

    is_deeply [
      Sentry::Deadline->earliest($late, undef, $early) == $early,
      Sentry::Deadline->earliest(undef, $late) == $late,
      Sentry::Deadline->earliest(undef),
      ],
      [!!1, !!1, undef];
  };

  it 'needs seconds of at least 0' => sub {
    my @errors = map {
      my $seconds = $_;
      eval { Sentry::Deadline->after($seconds); 1 };
      $@ =~ s/ at \S+ line .*//sr;
    } -1, 'inf', undef;
    push @errors, map {
      my $seconds = $_;
      eval { Sentry::Deadline->after(1)->extended_by($seconds); 1 };
      $@ =~ s/ at \S+ line .*//sr;
    } -1;

    is_deeply \@errors,
      [
        q{A deadline needs seconds of at least 0, not '-1'},
        q{A deadline needs seconds of at least 0, not 'inf'},
        q{A deadline needs seconds of at least 0, not 'undef'},
        q{A deadline needs seconds of at least 0, not '-1'},
      ];
  };
};

runtests;
