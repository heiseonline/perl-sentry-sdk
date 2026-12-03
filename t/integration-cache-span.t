use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Integration::CacheSpan
  qw(byte_size cache_span_context host_and_port);

describe 'Sentry::Integration::CacheSpan' => sub {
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

  it 'counts bytes, not characters, and knows no size of references' => sub {
    is_deeply [
      byte_size('abc', undef, "\x{e4}"), byte_size("\x{263a}"),
      byte_size(), byte_size('abc', { a => 1 }),
      ],
      [4, 3, 0, undef];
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
