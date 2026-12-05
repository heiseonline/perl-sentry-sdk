use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::FakeServer;
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Sentry::Client;
use Sentry::Integration::CacheMemcached;
use Sentry::JSON qw(false true);
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

plan skip_all => 'Cache::Memcached not installed'
  if !eval { require Cache::Memcached; 1 };

my $server = Local::FakeServer->memcached;
my $peer   = {
  'network.peer.address' => '127.0.0.1',
  'network.peer.port'    => $server->port,
};

Sentry::Integration::CacheMemcached->new->setup_once;

describe 'Sentry::Integration::CacheMemcached' => sub {
  my $clock;
  my ($memd, $span);

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        traces_sample_rate => 1,
        transport          => Sentry::Transport::Memory->new
      }
    ));
    $memd = Cache::Memcached->new(servers => [$server->address],
      namespace => 'app:');
    $memd->flush_all;
    Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
    $span = start_root_span();
  };

  after each => sub { $clock->unfreeze };

  my $spans = sub {
    return [
      map { [
        $_->{attributes}{'sentry.op'}, $_->{name},
        attributes_of($_),             $_->{status}
      ] } sent_spans()->@*
    ];
  };
  my $cache = sub ($op, $name, %attributes) {
    return [$op, $name, { %$peer, %attributes }, 'ok'];
  };

  it 'records reads with hits and sizes' => sub {
    $memd->set('a', 'hello');
    $memd->set('b', "\x{263a}");
    $memd->get('a');
    $memd->get('nope');
    $memd->get_multi('a', 'b', 'nope');
    $memd->get_multi('nope');

    is_deeply $spans->(),
      [
        $cache->(
          'cache.put', 'a',
          'cache.key'       => ['a'],
          'cache.write'     => true,
          'cache.item_size' => 5
        ),
        $cache->(
          'cache.put', 'b',
          'cache.key'       => ['b'],
          'cache.write'     => true,
          'cache.item_size' => 3
        ),
        $cache->(
          'cache.get', 'a',
          'cache.key'       => ['a'],
          'cache.hit'       => true,
          'cache.item_size' => 5
        ),
        $cache->(
          'cache.get', 'nope',
          'cache.key' => ['nope'],
          'cache.hit' => false
        ),
        $cache->(
          'cache.get', 'a, b, nope',
          'cache.key'       => ['a', 'b', 'nope'],
          'cache.hit'       => true,
          'cache.item_size' => 8
        ),
        $cache->(
          'cache.get', 'nope',
          'cache.key' => ['nope'],
          'cache.hit' => false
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

    my @messages = map { $_->{message} } breadcrumbs()->@*;
    is_deeply [
      map { [
        $_->{attributes}{'sentry.op'}, shift @messages,
        $_->{attributes}{'cache.write'}
      ] } sent_spans()->@*
      ],
      [
        ['cache.put',    'add a',        true],
        ['cache.put',    'add a',        false],
        ['cache.put',    'replace nope', false],
        ['cache.put',    'incr a',       true],
        ['cache.put',    'decr nope',    false],
        ['cache.remove', 'delete a',     true],
        ['cache.remove', 'remove a',     false],
        ['cache.flush',  'flush_all',    true],
      ];
  };

  it 'records the keys of the application, not their size of references' =>
    sub {
      $memd->set([42, 'hashed'], { a => 1 });
      $memd->get('hashed');
      $memd->flush_all;

      is_deeply $spans->(),
      [
        $cache->(
          'cache.put', 'hashed',
          'cache.key'   => ['hashed'],
          'cache.write' => true
        ),
        $cache->(
          'cache.get', 'hashed',
          'cache.key' => ['hashed'],
          'cache.hit' => true
        ),
        $cache->('cache.flush', 'flush_all', 'cache.write' => true),
      ];
    };

  it 'records nothing about the cache for failed operations' => sub {
    my $error = eval { $memd->append('a', {}); 1 } ? undef : $@;

    is_deeply [
      $error =~ /\Aappend or prepend cannot take a reference/ ? 1 : $error,
      $spans->()
      ],
      [1, [['cache.put', 'a', { 'cache.key' => ['a'], %$peer }, 'error']]];
  };

  it 'adds breadcrumbs' => sub {
    $memd->set('a', 'secret');
    $memd->get_multi('a', 'b');
    $memd->flush_all;

    is_deeply breadcrumbs(),
      [
        {
          timestamp => EPOCH,
          type      => 'query',
          category  => 'memcached',
          message   => 'set a',
          data      => { 'cache.write' => true },
        },
        {
          timestamp => EPOCH,
          type      => 'query',
          category  => 'memcached',
          message   => 'get_multi a b',
          data      => { 'cache.hit' => true },
        },
        {
          timestamp => EPOCH,
          type      => 'query',
          category  => 'memcached',
          message   => 'flush_all',
          data      => { 'cache.write' => true },
        },
      ];
  };

  it 'keeps the results' => sub {
    $memd->set('a', 'hello');

    is_deeply [
      scalar $memd->get('a'),     [$memd->get('a')],
      $memd->get_multi('a', 'b'), $memd->incr('nope'),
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

    is_deeply attributes_of(sent_spans()->[0]),
      { 'cache.key' => ['a'], 'cache.hit' => false };
  };

  it 'records no spans without an active span' => sub {
    Sentry::Scope->get_current_scope->set_span(undef);
    $memd->get('a');

    is_deeply [$spans->(), scalar breadcrumbs()->@*], [[], 1];
  };

  it 'is inactive when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        default_integrations => 0,
        transport            => Sentry::Transport::Memory->new
      }
    ));
    $memd->get('a');

    is_deeply [$spans->(), breadcrumbs()], [[], []];
  };
};

runtests;
