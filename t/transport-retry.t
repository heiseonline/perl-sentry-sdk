use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Errno ();
use Local::Fork qw(in_child);
use Local::Mock qw(stub);
use Sentry::Internal::Clock;
use Sentry::Internal::Deadline;
use Sentry::Internal::Transport::Response;
use Sentry::Internal::Transport::Retry;
use Sentry::Internal::Random;

sub refused() {
  return Sentry::Internal::Transport::Response->new(
    error => 'Connection refused',
    transient => !!1,
  );
}

# The system's monotonic clock, which deadlines go by
my $now;

sub retry($timeout = 2) {
  return Sentry::Internal::Transport::Retry->new(timeout => $timeout);
}

# The pauses as a delivery takes them, each attempt taking $attempt
# seconds. Of a request the application does not wait for, unless $waited;
# $deadline: the request's (flush, shutdown_timeout).
sub pauses($retry, %args) {
  my @pauses;
  for (1 .. $args{count} // 10) {
    $now += $args{attempt} // 0;
    my $pause = $retry->pause_after(
      refused(),
      !!$args{waited},
      $args{deadline},
    );
    push @pauses, $pause;
    last if !defined $pause;
    $now += $pause;
  }
  return \@pauses;
}

describe 'Sentry::Internal::Transport::Retry' => sub {
  # The middle of the jitter: the pauses as configured
  before each => sub {
    $now = 1000;
    stub('Sentry::Internal::Clock', 'system_monotonic', sub () { $now });
    stub('Sentry::Internal::Random', 'random', sub () { 0.5 });
  };

  # No application waits for it: an envelope outlives an outage of Sentry
  # or a proxy of half a minute
  it 'backs off exponentially in the background, 30 seconds from the first ' .
    'attempt' => sub {
    is_deeply pauses(retry()), [0.2, 0.4, 0.8, 1.6, 3.2, 6.4, 12.8, undef];
  };

  it 'counts the time the attempts take against the 30 seconds' => sub {
    is_deeply pauses(retry(), attempt => 2), [
      0.2,
      0.4,
      0.8,
      1.6,
      3.2,
      6.4,
      undef,
    ];
  };

  # A CGI process pays it with every event while Sentry is down
  it 'pauses only once, 0.2 seconds, where the application waits' => sub {
    is_deeply pauses(retry(), waited => !!1), [0.2, undef];
  };

  # One with less would only time out, hiding why it retried
  it 'retries where the application waits only with a quarter of a second ' .
    'left of the timeout' => sub {
    is_deeply [map { pauses(retry($_), waited => !!1) } 0.4, 0.5],
      [[undef], [0.2, undef]];
  };

  # flush, or shutdown_timeout at exit
  it 'retries only with a quarter of a second left before the deadline of ' .
    'the request' => sub {
    is_deeply pauses(retry(), deadline => Sentry::Internal::Deadline->after(1)),
      [0.2, 0.4, undef];
  };

  it 'varies the pauses by up to a quarter' => sub {
    my @randoms = (0, 0.999999);
    stub('Sentry::Internal::Random', 'random', sub () { shift @randoms });

    is_deeply [map { 0 + sprintf '%.3f', $_ } pauses(retry(), count => 2)->@*],
      [0.15, 0.5];
  };

  # Spec: foundations/client-reports/#how-to-handle-failed-requests, a
  # response is final; 5xx included
  it 'does not retry what Sentry answered, whatever the delivery says' => sub {
    my $retry = retry();

    is_deeply
      [
        map {
          $retry->pause_after(
            Sentry::Internal::Transport::Response->new(
              status => $_,
              transient => !!1,
            ),
            !!0,
          )
        } 200, 400, 413, 429, 500, 503,
      ],
      [undef, undef, undef, undef, undef, undef];
  };

  it 'does not retry failures that would fail again' => sub {
    is
      retry()->pause_after(
        Sentry::Internal::Transport::Response->new(
          error => 'Size of response body exceeds the maximum allowed of 65536',
        ),
        !!0,
      ),
      undef;
  };

  # Other requests learned meanwhile that Sentry is unreachable or limits
  # the envelope
  it 'gives up once sending may no longer go on' => sub {
    my $allowed = !!1;
    my $retry = Sentry::Internal::Transport::Retry->new(
      timeout => 2,
      allows => sub () { $allowed },
    );
    my $first = $retry->pause_after(refused(), !!0);
    $allowed = !!0;

    is_deeply [$first, $retry->pause_after(refused(), !!0)], [0.2, undef];
  };

  it 'counts only retries it allowed' => sub {
    my $retry = retry();
    $retry->pause_after(
      Sentry::Internal::Transport::Response->new(status => 503),
      !!0,
    );

    is $retry->pause_after(refused(), !!0), 0.2;
  };
};

# The workers of a server come back at different times, also those forked
# after their parent drew random numbers
it 'varies the pauses in each forked child' => sub {
  Sentry::Internal::Random::random();
  my @pauses =
    map { in_child(sub { retry()->pause_after(refused(), !!0) }) } 1 .. 2;

  is_deeply [scalar(grep { defined } @pauses), $pauses[0] != $pauses[1]],
    [2, !!1];
};

it 'knows the socket errors that may be gone a moment later' => sub {
  my @transient = map {
    local $! = $_;
    "$!";
  } Errno::ECONNREFUSED(),
    Errno::ECONNRESET(),
    Errno::EHOSTUNREACH(),
    Errno::ETIMEDOUT();

  is_deeply
    [
      map { Sentry::Internal::Transport::Retry->is_socket_error($_) }
        @transient,
        'nodename nor servname provided, or not known',
        'Name or service not known',
        undef,
    ],
    [!!1, !!1, !!1, !!1, !!0, !!0, !!0];
};

runtests;
