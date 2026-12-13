use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::DataScrubber;
use Sentry::Instrumentation::Cache qw(
  byte_size cache_outcome cache_span_context host_and_port network_peer ttl
);
use Sentry::Internal::JSON qw(json_false json_true);
use Sentry::Test::Clock;

my $scrubber = Sentry::DataScrubber->new;

describe 'Sentry::Instrumentation::Cache' => sub {
  it 'describes cache operations by their keys' => sub {
    is_deeply
      [
        cache_span_context(
          $scrubber,
          'cache.get',
          ['a', 'b'],
          'cache.hit' => 1,
        ),
        cache_span_context($scrubber, 'cache.flush', []),
      ],
      [
        {
          op => 'cache.get',
          description => 'a, b',
          data => { 'cache.key' => ['a', 'b'], 'cache.hit' => 1 },
        },
        { op => 'cache.flush', description => '', data => {} },
      ];
  };

  # Session stores use the session id as key, e.g.
  # Plack::Session::Store::Cache. Span names are not scrubbed on the server.
  it 'shows ids and tokens of keys only as its scrubber lets it, not in names' => sub {
    my $key = 'session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60';

    is_deeply
      [
        map {
          cache_span_context(
            Sentry::DataScrubber->new(send_default_pii => $_),
            'cache.get',
            [$key],
          )
        } 0, 1,
      ],
      [
        map {
          {
            op => 'cache.get',
            description => 'session:*',
            data => { 'cache.key' => [$_] },
          }
        } 'session:*', $key,
      ];
  };

  it 'counts bytes, not characters, and knows no size of references' => sub {
    is_deeply
      [
        byte_size('abc', undef, "\x{e4}"),
        byte_size("\x{263a}"),
        byte_size(),
        byte_size('abc', { a => 1 }),
      ],
      [4, 3, 0, undef];
  };

  it 'counts the time to live in whole seconds from now, rounded up' => sub {
    my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
    my @ttl = (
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
    is_deeply
      [
        [host_and_port('cache.example.com:11211')],
        [host_and_port('[::1]:6379')],
        [host_and_port('/var/run/redis.sock')],
        [host_and_port('cache.example.com')],
        [host_and_port(undef)],
        [host_and_port(['cache.example.com:11211', 2])],
      ],
      [['cache.example.com', 11211], ['::1', 6379], [], [], [], []];
  };

  it 'names the server of network addresses only as network peer' => sub {
    is_deeply
      [
        { network_peer(host_and_port('cache.example.com:11211')) },
        { network_peer(host_and_port('[::1]:6379')) },
        { network_peer(host_and_port('/var/run/redis.sock')) },
        { network_peer(host_and_port(undef)) },
        { network_peer('cache.example.com') },
      ],
      [
        {
          'network.peer.address' => 'cache.example.com',
          'network.peer.port' => 11211,
        },
        { 'network.peer.address' => '::1', 'network.peer.port' => 6379 },
        {},
        {},
        { 'network.peer.address' => 'cache.example.com' },
      ];
  };

  it 'names the outcome of operations, leaving out what is unknown' => sub {
    is_deeply
      [
        { cache_outcome(hit => !!1, item_size => 3) },
        { cache_outcome(hit => !!0, item_size => undef) },
        { cache_outcome(write => 1, item_size => 0, ttl => 60) },
        { cache_outcome(write => undef) },
      ],
      [
        { 'cache.hit' => json_true, 'cache.item_size' => 3 },
        { 'cache.hit' => json_false },
        {
          'cache.write' => json_true,
          'cache.item_size' => 0,
          'cache.ttl' => 60,
        },
        {},
      ];
  };

  it 'dies on outcomes it does not know' => sub {
    is_deeply [eval { cache_outcome(hits => 1) } // $@ =~ s/ at .*//sr],
      ['Unknown cache outcome: hits'];
  };
};

runtests;
