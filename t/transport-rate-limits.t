# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::Date;
use Mojo::Headers;
use Sentry::Transport::RateLimits;

my $now = 1_000_000;

sub limits_after ($code, %headers) {
  my $limits = Sentry::Transport::RateLimits->new;
  $limits->update($code, Mojo::Headers->new->from_hash(\%headers), $now);
  return $limits;
}

sub until_of ($limits, @categories) {
  return [map { $limits->limited_until($_) - $now } @categories];
}

describe 'Sentry::Transport::RateLimits' => sub {
  it 'applies all entries of X-Sentry-Rate-Limits' => sub {
    my $limits = limits_after(200,
      'X-Sentry-Rate-Limits' => '60:transaction;span:org, 120:error:key');

    is_deeply until_of($limits, qw(transaction span error attachment)),
      [60, 60, 120, -$now];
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

  it 'ignores malformed entries' => sub {
    my $limits = limits_after(200,
      'X-Sentry-Rate-Limits' => 'garbage, :error, 10:error:org');

    is_deeply until_of($limits, qw(error transaction)), [10, -$now];
  };

  it 'prefers X-Sentry-Rate-Limits over Retry-After' => sub {
    my $limits = limits_after(
      429,
      'X-Sentry-Rate-Limits' => '10:transaction:org',
      'Retry-After'          => 3600,
    );

    is_deeply until_of($limits, qw(transaction error)), [10, -$now];
  };

  it 'reads Retry-After in seconds and as HTTP-date' => sub {
    is_deeply [
      until_of(limits_after(429, 'Retry-After' => 30), 'error'),
      until_of(
        limits_after(429, 'Retry-After' => Mojo::Date->new($now + 120)),
        'error'
      ),
      until_of(limits_after(429, 'Retry-After' => 'garbage'), 'error'),
      until_of(limits_after(429),                             'error'),
      ],
      [[30], [120], [60], [60]];
  };

  it 'ignores Retry-After without 429' => sub {
    is_deeply until_of(limits_after(503, 'Retry-After' => 30), 'error'),
      [-$now];
  };

  it 'knows whether a category is limited at a given time' => sub {
    my $limits = limits_after(200, 'X-Sentry-Rate-Limits' => '60:error:org');

    is_deeply [
      $limits->is_limited('error',       $now + 59),
      $limits->is_limited('error',       $now + 60),
      $limits->is_limited('transaction', $now),
      ],
      [!!1, !!0, !!0];
  };
};

runtests;
