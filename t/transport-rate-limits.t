use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use List::Util        qw(max);
use Local::LinearTime qw(linear_ok);
use Sentry::Clock;
use Sentry::Test::Clock;
use Sentry::Transport::RateLimits;
use Sentry::Transport::Response;

sub limits_after ($code, %headers) {
  my $limits = Sentry::Transport::RateLimits->new;
  $limits->update(Sentry::Transport::Response->new(
    status      => $code,
    rate_limits => $headers{'X-Sentry-Rate-Limits'},
    retry_after => $headers{'Retry-After'},
  ));
  return $limits;
}

# The seconds each category is limited for
sub until_of ($limits, @categories) {
  return [map { max 0, $limits->limited_until($_) - Sentry::Clock::monotonic() }
      @categories];
}

describe 'Sentry::Transport::RateLimits' => sub {
  my $clock;

  # Retry-After as HTTP-date is read by the wall clock
  before each => sub { $clock = Sentry::Test::Clock->freeze(1_000_000) };
  after each => sub { $clock->unfreeze };
  it 'applies all entries of X-Sentry-Rate-Limits' => sub {
    my $limits = limits_after(200,
      'X-Sentry-Rate-Limits' => '60:transaction;span:org, 120:error:key');

    is_deeply until_of($limits, qw(transaction span error attachment)),
      [60, 60, 120, 0];
  };

  it 'limits all categories for an empty category list' => sub {
    my $limits = limits_after(429,
      'X-Sentry-Rate-Limits' => '30::organization, 90:error:project');

    is_deeply until_of($limits, qw(error transaction)), [90, 30];
  };

  it 'keeps the longer of two limits' => sub {
    my $limits = limits_after(200,
      'X-Sentry-Rate-Limits' => '120:error:key, 10:error:org');

    is_deeply until_of($limits, 'error'), [120];
  };

  # A broken proxy (or one in the way) must not silence the SDK for good
  it 'limits for an hour at most' => sub {
    my @limits = (
      limits_after(
        200,
        'X-Sentry-Rate-Limits' => '99999999999999999999:error:org, 7200::org'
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
      limits_after(429, 'Retry-After'          => '2.5'),
    );

    is_deeply [map { until_of($_, qw(error transaction)) } @limits],
      [[1.5, 0.25], [2.5, 2.5]];
  };

  it 'ignores malformed entries' => sub {
    my $limits = limits_after(200,
      'X-Sentry-Rate-Limits' => 'garbage, :error, 10:error:org');

    is_deeply until_of($limits, qw(error transaction)), [10, 0];
  };

  it 'reads entries in linear time' => sub {
    my $header_of = sub ($size) { '10:error:' . (' ' x $size) . 'x' };
    linear_ok(
      sub ($size) {
        my $header = $header_of->($size);
        sub { limits_after(200, 'X-Sentry-Rate-Limits' => $header) }
      },
      4096
    );
    is_deeply until_of(
      limits_after(200, 'X-Sentry-Rate-Limits' => $header_of->(65536)),
      'error'),
      [10];
  };

  it 'prefers X-Sentry-Rate-Limits over Retry-After' => sub {
    my $limits = limits_after(
      429,
      'X-Sentry-Rate-Limits' => '10:transaction:org',
      'Retry-After'          => 3600,
    );

    is_deeply until_of($limits, qw(transaction error)), [10, 0];
  };

  # A 429 limits something: falls back to Retry-After or 60 seconds
  it 'limits all categories on 429 if no entry can be read' => sub {
    is_deeply [
      until_of(
        limits_after(429, 'X-Sentry-Rate-Limits' => 'garbage, :error'),
        qw(error transaction)
      ),
      until_of(
        limits_after(
          429,
          'X-Sentry-Rate-Limits' => 'garbage',
          'Retry-After'          => 30
        ),
        'error'
      ),
      ],
      [[60, 60], [30]];
  };

  it 'reads Retry-After in seconds and as HTTP-date' => sub {
    is_deeply [
      until_of(limits_after(429, 'Retry-After' => 30), 'error'),
      until_of(
        limits_after(429, 'Retry-After' => 'Mon, 12 Jan 1970 13:48:40 GMT'),
        'error'
      ),
      until_of(
        limits_after(429, 'Retry-After' => 'Mon, 12 Foo 1970 13:48:40 GMT'),
        'error'
      ),
      until_of(limits_after(429, 'Retry-After' => 'garbage'), 'error'),
      until_of(limits_after(429),                             'error'),
      ],
      [[30], [120], [60], [60], [60]];
  };

  it 'ignores Retry-After without 429' => sub {
    is_deeply until_of(limits_after(503, 'Retry-After' => 30), 'error'), [0];
  };

  it 'knows whether a category is limited' => sub {
    my $limits = limits_after(200, 'X-Sentry-Rate-Limits' => '60:error:org');
    my @limited
      = ($limits->is_limited('transaction'), $limits->is_limited('error'));
    $clock->advance(59);
    push @limited, $limits->is_limited('error');
    $clock->advance(1);
    push @limited, $limits->is_limited('error');

    is_deeply \@limited, [!!0, !!1, !!1, !!0];
  };

  # Setting the system's time must neither end a limit nor prolong it
  it 'keeps to a limit by the monotonic clock' => sub {
    my $limits = limits_after(200, 'X-Sentry-Rate-Limits' => '60:error:org');
    $clock->set_wall_clock(1_000_000 + 3600);
    my @limited = ($limits->is_limited('error'));
    $clock->set_wall_clock(1_000_000 - 3600)->advance(60);
    push @limited, $limits->is_limited('error');

    is_deeply \@limited, [!!1, !!0];
  };
};

runtests;
