use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use List::Util qw(max);
use Local::Capture qw(debug_log_of);
use Sentry::Internal::Clock;
use Sentry::Internal::DataCategory;
use Sentry::Test::Clock;
use Sentry::Internal::Transport::RateLimits;
use Sentry::Internal::Transport::Response;

sub limits_after($code, %headers) {
  my $limits = Sentry::Internal::Transport::RateLimits->new;
  $limits->update(
    Sentry::Internal::Transport::Response->new(
      status => $code,
      rate_limits => $headers{'X-Sentry-Rate-Limits'},
      retry_after => $headers{'Retry-After'},
    ),
  );
  return $limits;
}

# The seconds each category is limited for
sub until_of($limits, @categories) {
  return [
    map {
      max 0,
        $limits->limited_until(Sentry::Internal::DataCategory->parse($_)) -
          Sentry::Internal::Clock::monotonic()
    } @categories,
  ];
}

describe 'Sentry::Internal::Transport::RateLimits' => sub {
  my $clock;

  # Retry-After as HTTP-date is read by the wall clock
  before each => sub { $clock = Sentry::Test::Clock->freeze(1_000_000) };
  after each => sub { $clock->unfreeze };
  it 'applies all entries of X-Sentry-Rate-Limits' => sub {
    my $limits = limits_after(
      200,
      'X-Sentry-Rate-Limits' => '60:transaction;span:org, 120:error:key',
    );

    is_deeply until_of($limits, qw(transaction span error attachment)),
      [60, 60, 120, 0];
  };

  it 'limits all categories for an empty category list' => sub {
    my $limits = limits_after(
      429,
      'X-Sentry-Rate-Limits' => '30::organization, 90:error:project',
    );

    is_deeply until_of($limits, qw(error transaction)), [90, 30];
  };

  it 'keeps the longer of two limits' => sub {
    my $limits = limits_after(
      200,
      'X-Sentry-Rate-Limits' => '120:error:key, 10:error:org',
    );

    is_deeply until_of($limits, 'error'), [120];
  };

  # A broken proxy (or one in the way) must not silence the SDK for good
  it 'limits for an hour at most' => sub {
    my @limits = (
      limits_after(
        200,
        'X-Sentry-Rate-Limits' => '99999999999999999999:error:org, 7200::org',
      ),
      limits_after(429, 'Retry-After' => '99999999999999999999'),
      limits_after(429, 'Retry-After' => 'Fri, 31 Dec 9999 23:59:59 GMT'),
    );

    is_deeply [map { until_of($_, qw(error transaction)) } @limits],
      [[3600, 3600], [3600, 3600], [3600, 3600]];
  };

  # rate-limiting.mdx: "an integer or a floating point number"
  it 'takes seconds with a fraction' => sub {
    my @limits = (
      limits_after(200, 'X-Sentry-Rate-Limits' => '1.5:error:org, 0.25::org'),
      limits_after(429, 'Retry-After' => '2.5'),
    );

    is_deeply [map { until_of($_, qw(error transaction)) } @limits],
      [[1.5, 0.25], [2.5, 2.5]];
  };

  it 'ignores malformed entries' => sub {
    my $limits = limits_after(
      200,
      'X-Sentry-Rate-Limits' => 'garbage, :error, 10:error:org',
    );

    is_deeply until_of($limits, qw(error transaction)), [10, 0];
  };

  # Perl's \d matches digits of other scripts, which are no number
  it 'reads seconds of ASCII digits only' => sub {
    my $limits = limits_after(
      200,
      'X-Sentry-Rate-Limits' => "\x{661}\x{662}:error:org, 10:transaction:org",
    );

    is_deeply until_of($limits, qw(error transaction)), [0, 10];
  };

  # Linear time: t/linear-work.t
  it 'reads entries with long runs of spaces' => sub {
    is_deeply
      until_of(
        limits_after(
          200,
          'X-Sentry-Rate-Limits' => '10:error:' . (' ' x 65536) . 'x',
        ),
        'error',
      ),
      [10];
  };

  it 'prefers X-Sentry-Rate-Limits over Retry-After' => sub {
    my $limits = limits_after(
      429,
      'X-Sentry-Rate-Limits' => '10:transaction:org',
      'Retry-After' => 3600,
    );

    is_deeply until_of($limits, qw(transaction error)), [10, 0];
  };

  # A 429 limits something: falls back to Retry-After or 60 seconds
  it 'limits all categories on 429 if no entry can be read' => sub {
    is_deeply
      [
        until_of(
          limits_after(429, 'X-Sentry-Rate-Limits' => 'garbage, :error'),
          qw(error transaction),
        ),
        until_of(
          limits_after(
            429,
            'X-Sentry-Rate-Limits' => 'garbage',
            'Retry-After' => 30,
          ),
          'error',
        ),
      ],
      [[60, 60], [30]];
  };

  it 'reads Retry-After in seconds and as HTTP-date' => sub {
    is_deeply
      [
        until_of(limits_after(429, 'Retry-After' => 30), 'error'),
        until_of(
          limits_after(429, 'Retry-After' => 'Mon, 12 Jan 1970 13:48:40 GMT'),
          'error',
        ),
        until_of(
          limits_after(429, 'Retry-After' => 'Mon, 12 Foo 1970 13:48:40 GMT'),
          'error',
        ),
        until_of(limits_after(429, 'Retry-After' => 'garbage'), 'error'),
        until_of(limits_after(429), 'error'),
      ],
      [[30], [120], [60], [60], [60]];
  };

  it 'logs a Retry-After it cannot read, for debugging' => sub {
    my $log = debug_log_of {
      limits_after(429, 'Retry-After' => $_)
        for 30,
          'Mon, 12 Jan 1970 13:48:40 GMT',
          'Mon, 12 Foo 1970 13:48:40 GMT',
          'garbage';
      limits_after(429);
    };

    is $log,
      '[Sentry::Transport::RateLimits] Unreadable Retry-After, waiting 60' .
        " seconds: Mon, 12 Foo 1970 13:48:40 GMT\n" .
        '[Sentry::Transport::RateLimits] Unreadable Retry-After, waiting 60' .
        " seconds: garbage\n";
  };

  it 'ignores Retry-After without 429' => sub {
    is_deeply until_of(limits_after(503, 'Retry-After' => 30), 'error'), [0];
  };

  it 'knows whether a category is limited' => sub {
    my $limits = limits_after(200, 'X-Sentry-Rate-Limits' => '60:error:org');
    my @limited = (
      $limits->is_limited(Sentry::Internal::DataCategory::TRANSACTION),
      $limits->is_limited(Sentry::Internal::DataCategory::ERROR),
    );
    $clock->advance(59);
    push @limited, $limits->is_limited(Sentry::Internal::DataCategory::ERROR);
    $clock->advance(1);
    push @limited, $limits->is_limited(Sentry::Internal::DataCategory::ERROR);

    is_deeply \@limited, [!!0, !!1, !!1, !!0];
  };

  # Setting the system's time must neither end a limit nor prolong it
  it 'keeps to a limit by the monotonic clock' => sub {
    my $limits = limits_after(200, 'X-Sentry-Rate-Limits' => '60:error:org');
    $clock->set_wall_clock(1_000_000 + 3600);
    my @limited = ($limits->is_limited(Sentry::Internal::DataCategory::ERROR));
    $clock->set_wall_clock(1_000_000 - 3600)->advance(60);
    push @limited, $limits->is_limited(Sentry::Internal::DataCategory::ERROR);

    is_deeply \@limited, [!!1, !!0];
  };
};

runtests;
