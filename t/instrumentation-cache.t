use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Instrumentation::Cache
  qw(byte_size cache_span_context host_and_port ttl);
use Sentry::Test::Clock;
use Sentry::Scope;

sub with_pii ($send_default_pii, $code) {
  fresh_scopes(Sentry::Client->new(
    _options => { send_default_pii => $send_default_pii }));
  return $code->();
}

describe 'Sentry::Instrumentation::Cache' => sub {
  it 'describes cache operations by their keys' => sub {
    is_deeply [
      cache_span_context('cache.get',   ['a', 'b'], 'cache.hit' => 1),
      cache_span_context('cache.flush', []),
      ],
      [
        {
          op          => 'cache.get',
          description => 'a, b',
          data        => { 'cache.key' => ['a', 'b'], 'cache.hit' => 1 },
        },
        { op => 'cache.flush', description => '', data => {} },
      ];
  };

  # Session stores use the session id as key, e.g.
  # Plack::Session::Store::Cache. Span names are not scrubbed on the server.
  it
    'shows ids and tokens of keys only with send_default_pii, not in names' =>
    sub {
      my $key     = 'session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60';
      my $context = sub { cache_span_context('cache.get', [$key]) };

      is_deeply [with_pii(0, $context), with_pii(1, $context)],
      [
        map { {
          op          => 'cache.get',
          description => 'session:*',
          data        => { 'cache.key' => [$_] },
        } } 'session:*',
        $key
      ];
    };

  it 'counts bytes, not characters, and knows no size of references' => sub {
    is_deeply [
      byte_size('abc', undef, "\x{e4}"), byte_size("\x{263a}"),
      byte_size(), byte_size('abc', { a => 1 }),
      ],
      [4, 3, 0, undef];
  };

  it 'counts the time to live in whole seconds from now, rounded up' => sub {
    my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
    my @ttl   = (
      ttl(in => 60),
      ttl(in => 0.3),
      ttl(in => -1),
      ttl(at => 1_767_225_660.5),
      ttl(at => 1_767_225_000),
    );
    $clock->unfreeze;

    is_deeply \@ttl, [60, 1, 0, 61, 0];
  };

  it 'splits network addresses only' => sub {
    is_deeply [
      [host_and_port('cache.example.com:11211')],
      [host_and_port('[::1]:6379')],
      [host_and_port('/var/run/redis.sock')],
      [host_and_port('cache.example.com')],
      [host_and_port(undef)],
      [host_and_port(['cache.example.com:11211', 2])],
      ],
      [['cache.example.com', 11211], ['::1', 6379], [], [], [], []];
  };
};

runtests;
