use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(for_all same);
use Sentry::Internal::Clock ();
use Sentry::Internal::DataCategory;
use Sentry::Internal::Transport::RateLimits;
use Sentry::Internal::Transport::Response;
use Sentry::Test::Clock;

# Rate limits come in headers of any server on the way, a proxy's too: see
# the examples in transport-rate-limits.t

use constant CATEGORIES => map {
  $_->value
} Sentry::Internal::DataCategory->all;

# A header of entries as Sentry writes them, and some garbage
sub rate_limits($random) {
  return join ',',
    $random->list(
      sub ($r) {
        $r->one_of(
          sub ($r) {
            join ':',
              $r->pick('0', '1', '60', '2.5', '99999', '-1', 'x', ''),
              join(
                ';',
                $r->list(sub ($r) { $r->pick(CATEGORIES, 'other') }, 3),
              ),
              $r->pick('organization', 'key', ''),
              'reason';
          },
          sub ($r) { $r->text },
        );
      },
      4,
    );
}

sub response($random) {
  return [
    $random->pick(200, 429, 500),
    rate_limits($random),
    $random->pick(undef, '30', '1.5', 'soon', 'Sun, 06 Nov 1994 08:49:37 GMT'),
  ];
}

# The seconds each category is limited for after the responses, in order
sub limits_after(@responses) {
  my $limits = Sentry::Internal::Transport::RateLimits->new;
  for my $response (@responses) {
    my ($status, $rate_limits, $retry_after) = @$response;
    $limits->update(
      Sentry::Internal::Transport::Response->new(
        status => $status,
        rate_limits => $rate_limits,
        retry_after => $retry_after,
      ),
    );
  }
  my $now = Sentry::Internal::Clock::monotonic();
  return {
    map {
      (
        $_ =>
          $limits->limited_until(Sentry::Internal::DataCategory->parse($_)) -
          $now,
      )
    } CATEGORIES,
  };
}

describe 'Sentry::Internal::Transport::RateLimits' => sub {
  my $clock;

  before each => sub { $clock = Sentry::Test::Clock->freeze(1_000_000) };
  after each => sub { $clock->unfreeze };

  it 'limits no category for longer than an hour, whatever the headers' => sub {
    for_all 'capped',
      sub ($random) { [$random->list(\&response, 3)] },
      sub ($responses) {
        my $limits = limits_after(@$responses);
        !grep { $_ > 3600 } values %$limits;
      };
  };

  it 'takes the longest limit, in whatever order responses come' => sub {
    for_all 'order',
      sub ($random) { [$random->list(\&response, 3)] },
      sub ($responses) {
        same limits_after(reverse @$responses), limits_after(@$responses);
      };
  };

  it 'never shortens a limit' => sub {
    for_all 'monotonic',
      sub ($random) { [$random->list(\&response, 3)] },
      sub ($responses) {
        my %before = limits_after(@$responses[0 .. $#$responses - 1])->%*;
        my $after = limits_after(@$responses);
        !grep { $after->{$_} < $before{$_} } CATEGORIES;
      };
  };
};

runtests;
