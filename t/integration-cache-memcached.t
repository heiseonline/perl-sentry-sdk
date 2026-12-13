use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::FakeServer;
use Local::Match qw(is_matching string_matching);
use Local::Mock qw(spy);
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::CacheMemcached;
use Sentry::Internal::JSON qw(json_false json_true);
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Storable ();

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

plan skip_all => 'Cache::Memcached not installed' if !eval {
  require Cache::Memcached;
  1;
};

my $server = Local::FakeServer->memcached;
my $peer = {
  'network.peer.address' => '127.0.0.1',
  'network.peer.port' => $server->port,
};

Sentry::Integration::CacheMemcached->new->setup_once;

describe 'Sentry::Integration::CacheMemcached' => sub {
  my $clock;
  my ($memd, $span);

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes(
      Sentry::Client->new(options => {
        traces_sample_rate => 1,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    $memd = Cache::Memcached->new(
      servers => [$server->address],
      namespace => 'app:',
    );
    $memd->flush_all;
    Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
    $span = start_root_span();
  };

  after each => sub { $clock->unfreeze };

  my $spans = sub {
    return [
      map {
        [
          $_->{attributes}{'sentry.op'},
          $_->{name},
          attributes_of($_),
          $_->{status},
        ]
      } sent_spans()->@*,
    ];
  };
  my $cache = sub ($op, $name, %attributes) {
    return [$op, $name, { %$peer, %attributes }, 'ok'];
  };
  my $breadcrumb = sub ($message, %data) {
    return {
      timestamp => EPOCH,
      type => 'query',
      category => 'memcached',
      message => $message,
      data => \%data,
    };
  };

  it 'records reads with hits and sizes' => sub {
    $memd->set('a', 'hello');
    $memd->set('b', "\x{263a}");
    $memd->get('a');
    $memd->get('nope');
    $memd->get_multi('a', 'b', 'nope');
    $memd->get_multi('nope');

    is_deeply $spans->(), [
      $cache->(
        'cache.put',
        'a',
        'cache.key' => ['a'],
        'cache.write' => json_true,
        'cache.item_size' => 5,
      ),
      $cache->(
        'cache.put',
        'b',
        'cache.key' => ['b'],
        'cache.write' => json_true,
        'cache.item_size' => 3,
      ),
      $cache->(
        'cache.get',
        'a',
        'cache.key' => ['a'],
        'cache.hit' => json_true,
        'cache.item_size' => 5,
      ),
      $cache->(
        'cache.get',
        'nope',
        'cache.key' => ['nope'],
        'cache.hit' => json_false,
      ),
      $cache->(
        'cache.get',
        'a, b, nope',
        'cache.key' => ['a', 'b', 'nope'],
        'cache.hit' => json_true,
        'cache.item_size' => 8,
      ),
      $cache->(
        'cache.get',
        'nope',
        'cache.key' => ['nope'],
        'cache.hit' => json_false,
      ),
    ];
  };

  it 'records whether writes happened' => sub {
    $memd->add('a', 1);
    $memd->add('a', 2);
    $memd->replace('nope', 1);
    $memd->incr('a', 5);
    $memd->decr('nope');
    $memd->delete('a');
    $memd->remove('a');
    $memd->flush_all;

    my $write = sub ($op, $key, $written, %data) {
      return $cache->(
        $op,
        $key,
        'cache.key' => [$key],
        'cache.write' => $written,
        %data,
      );
    };
    is_deeply [$spans->(), breadcrumbs()],
      [
        [
          $write->('cache.put', 'a', json_true, 'cache.item_size' => 1),
          $write->('cache.put', 'a', json_false, 'cache.item_size' => 1),
          $write->('cache.put', 'nope', json_false, 'cache.item_size' => 1),
          $write->('cache.put', 'a', json_true),
          $write->('cache.put', 'nope', json_false),
          $write->('cache.remove', 'a', json_true),
          $write->('cache.remove', 'a', json_false),
          $cache->('cache.flush', 'flush_all', 'cache.write' => json_true),
        ],
        [
          $breadcrumb->('add a', 'cache.write' => json_true),
          $breadcrumb->('add a', 'cache.write' => json_false),
          $breadcrumb->('replace nope', 'cache.write' => json_false),
          $breadcrumb->('incr a', 'cache.write' => json_true),
          $breadcrumb->('decr nope', 'cache.write' => json_false),
          $breadcrumb->('delete a', 'cache.write' => json_true),
          $breadcrumb->('remove a', 'cache.write' => json_false),
          $breadcrumb->('flush_all', 'cache.write' => json_true),
        ],
      ];
  };

  # The client stores references frozen by Storable
  it 'records the keys of the application and the size of references' => sub {
    my $size = length Storable::nfreeze({ a => 1 });
    $memd->set([42, 'hashed'], { a => 1 });
    $memd->get('hashed');
    $memd->get_multi('hashed', 'b');
    $memd->flush_all;

    is_deeply $spans->(), [
      $cache->(
        'cache.put',
        'hashed',
        'cache.key' => ['hashed'],
        'cache.write' => json_true,
        'cache.item_size' => $size,
      ),
      $cache->(
        'cache.get',
        'hashed',
        'cache.key' => ['hashed'],
        'cache.hit' => json_true,
        'cache.item_size' => $size,
      ),
      $cache->(
        'cache.get',
        'hashed, b',
        'cache.key' => ['hashed', 'b'],
        'cache.hit' => json_true,
        'cache.item_size' => $size,
      ),
      $cache->('cache.flush', 'flush_all', 'cache.write' => json_true),
    ];
  };

  # https://getsentry.github.io/sentry-conventions/attributes/cache/#cache-ttl:
  # seconds from the write; none if never. Memcached takes times beyond 30
  # days as Unix time, negative ones as expired.
  it 'records the time to live of writes' => sub {
    $memd->set('a', 'x', 60);
    $memd->add('b', 'x', EPOCH + 120);
    $memd->replace('a', 'x', -1);
    $memd->set('a', 'x', 0.5);
    $memd->set('a', 'x');
    $memd->append('a', 'y');

    is_deeply [map { $_->{attributes}{'cache.ttl'} } sent_spans()->@*],
      [60, 120, 0, undef, undef, undef];
  };

  it 'records nothing about the cache for failed operations' => sub {
    my $error = eval {
      $memd->append('a', {});
      1;
    }
      ? undef
      : $@;

    is_matching [$error, $spans->()],
      [
        string_matching(qr/\Aappend or prepend cannot take a reference/),
        [['cache.put', 'a', { 'cache.key' => ['a'], %$peer }, 'error']],
      ];
  };

  it 'adds breadcrumbs' => sub {
    $memd->set('a', 'secret');
    $memd->get_multi('a', 'b');
    $memd->flush_all;

    is_deeply breadcrumbs(), [
      $breadcrumb->('set a', 'cache.write' => json_true),
      $breadcrumb->('get_multi a b', 'cache.hit' => json_true),
      $breadcrumb->('flush_all', 'cache.write' => json_true),
    ];
  };

  it 'keeps the results' => sub {
    $memd->set('a', 'hello');

    is_deeply
      [
        scalar $memd->get('a'),
        [$memd->get('a')],
        $memd->get_multi('a', 'b'),
        $memd->incr('nope'),
      ],
      ['hello', ['hello'], { a => 'hello' }, undef];
  };

  it 'leaves out the server when the key chooses it' => sub {
    $memd->set_servers([$server->address, '127.0.0.1:9']);
    {
      # Cache::Memcached warns when the refused connection shows only on
      # sending, as on macOS
      local $SIG{__WARN__} = sub ($warning) {
        warn $warning if $warning !~ m{Cache/Memcached\.pm line};
      };
      $memd->get('a');
    }

    is_deeply attributes_of(sent_spans()->[0]), {
      'cache.key' => ['a'],
      'cache.hit' => json_false,
    };
  };

  # Freezing again costs as much as the client's own freezing
  it 'freezes references for their size only for recorded spans' => sub {
    my $freezes = sub ($sample_rate) {
      fresh_scopes(
        Sentry::Client->new(options => {
          traces_sample_rate => $sample_rate,
          transport => Sentry::Transport::Memory->new,
        }),
      );
      start_root_span();
      my $nfreeze = spy('Storable', 'nfreeze');
      $memd->set('a', { a => 1 });
      my $hit = $memd->get('a');
      return scalar $nfreeze->calls->@*;
    };

    # The client freezes once, the integration once per recorded span
    is_deeply [$freezes->(0), $freezes->(1)], [1, 3];
  };

  it 'records no spans without an active span' => sub {
    Sentry::Scope->get_current_scope->set_span(undef);
    $memd->get('a');

    is_deeply [$spans->(), scalar breadcrumbs()->@*], [[], 1];
  };

  it 'is inactive when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        default_integrations => 0,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    $memd->get('a');

    is_deeply [$spans->(), breadcrumbs()], [[], []];
  };
};

runtests;
