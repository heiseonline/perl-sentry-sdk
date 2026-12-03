use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Client;
use Sentry::Integration::CacheSpan
  qw(byte_size cache_span_context host_and_port shown_key);
use Sentry::Scope;

sub with_pii ($send_default_pii, $code) {
  Sentry::Scope->_reset;
  Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
    _options => { send_default_pii => $send_default_pii }
  ));
  return $code->();
}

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

  # Session stores use the session id as key, e.g. Plack::Session::Store::Cache
  it 'shows ids and tokens of keys only with send_default_pii' => sub {
    my @keys = (
      'session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60', 'user:42:profile',
      'reset/Xk3_aB9-QpZ2r7LmWv8yT4',             'page:about-us',
    );
    my $context = sub { cache_span_context('cache.get', [$keys[0]]) };

    is_deeply [
      with_pii(0, sub { [(map { shown_key($_) } @keys), $context->()] }),
      with_pii(1, sub { [shown_key($keys[0]), $context->()->{description}] }),
      ],
      [
        [
          'session:*',
          'user:*:profile',
          'reset/*',
          'page:about-us',
          {
            op          => 'cache.get',
            description => 'session:*',
            data        => { 'cache.key' => ['session:*'] },
          },
        ],
        [($keys[0]) x 2],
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
