use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Errno       ();
use Local::Fork qw(in_child);
use Local::Mock qw(stub);
use Sentry::Internal::Deadline;
use Sentry::Internal::Transport::Response;
use Sentry::Internal::Transport::Retry;
use Sentry::Internal::Random;

sub refused () {
  return Sentry::Internal::Transport::Response->new(
    error     => 'Connection refused',
    transient => !!1
  );
}

sub retry ($seconds = 10) {
  return Sentry::Internal::Transport::Retry->new(
    deadline => Sentry::Internal::Deadline->after($seconds));
}

# Of a request the application does not wait for, unless $waited
sub pauses ($retry, $count = 3, $waited = !!0) {
  return [map { $retry->pause_after(refused(), $waited) } 1 .. $count];
}

describe 'Sentry::Internal::Transport::Retry' => sub {

  # The middle of the jitter: the pauses as configured
  before each => sub {
    stub('Sentry::Internal::Random', 'random', sub () {0.5});
  };

  it 'pauses 0.2, then 1 second in the background, then gives up' => sub {
    is_deeply pauses(retry()), [0.2, 1, undef];
  };

  # A CGI process pays it with every event while Sentry is down
  it 'pauses only 0.2 seconds where the application waits' => sub {
    is_deeply pauses(retry(), 3, !!1), [0.2, undef, undef];
  };

  it 'varies the pauses by up to a quarter' => sub {
    my @randoms = (0, 0.999999);
    stub('Sentry::Internal::Random', 'random', sub () { shift @randoms });

    is_deeply [map { 0+ sprintf '%.3f', $_ } pauses(retry(), 2)->@*],
      [0.15, 1.25];
  };

  it 'does not retry what Sentry answered, whatever the delivery says' =>
    sub {
      my $retry = retry();

      is_deeply [
        map {
          $retry->pause_after(
            Sentry::Internal::Transport::Response->new(
              status    => $_,
              transient => !!1
            ),
            !!0
          )
        } 200,
        413, 429, 500,
        503
      ],
      [undef, undef, undef, undef, undef];
    };

  it 'does not retry failures that would fail again' => sub {
    is retry()->pause_after(
      Sentry::Internal::Transport::Response->new(
        error => 'Size of response body exceeds the maximum allowed of 65536'
      ),
      !!0
      ),
      undef;
  };

  # One with less would only time out, hiding why it retried
  it 'leaves a quarter of a second for the attempt after the pause' => sub {
    is_deeply [pauses(retry(0.4), 1), pauses(retry(0.5), 2)],
      [[undef], [0.2, undef]];
  };

  it 'counts only retries it allowed' => sub {
    my $retry = retry();
    $retry->pause_after(
      Sentry::Internal::Transport::Response->new(status => 503), !!0);

    is $retry->pause_after(refused(), !!0), 0.2;
  };
};

# The workers of a server come back at different times, also those forked
# after their parent drew random numbers
it 'varies the pauses in each forked child' => sub {
  Sentry::Internal::Random::random();
  my @pauses = map {
    in_child(sub { retry()->pause_after(refused(), !!0) })
  } 1 .. 2;

  is_deeply [scalar(grep {defined} @pauses), $pauses[0] != $pauses[1]],
    [2, !!1];
};

it 'knows the socket errors that may be gone a moment later' => sub {
  my @transient = map { local $! = $_; "$!" } Errno::ECONNREFUSED(),
    Errno::ECONNRESET(), Errno::EHOSTUNREACH(), Errno::ETIMEDOUT();

  is_deeply [
    map { Sentry::Internal::Transport::Retry->is_socket_error($_) }
      @transient,
    'nodename nor servname provided, or not known',
    'Name or service not known',
    undef
    ],
    [!!1, !!1, !!1, !!1, !!0, !!0, !!0];
};

runtests;
