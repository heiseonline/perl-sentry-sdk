use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::FakeServer;
use Local::Recorded qw(breadcrumbs);
use Local::Scopes   qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::Redis;
use Sentry::JSON qw(false true);
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Tracing::Span;

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

my @clients = grep { eval "require $_; 1" } qw(Redis Redis::Fast);
plan skip_all => 'Neither Redis nor Redis::Fast installed' if !@clients;

my $server = Local::FakeServer->redis;
my ($host, $port) = ('127.0.0.1', $server->port);

my $integration;

my $init = sub (%options) {
  fresh_scopes();
  $integration = Sentry::Integration::Redis->new(%options);
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(_options => { integrations => [$integration] }));
};
$init->();
Sentry::Integration::Redis->new->setup_once;

# Spans as [op, description, data, status, [children]]
sub tree ($span) {
  return [map { [$_->op, $_->description, $_->data, $_->status, tree($_)] }
      $span->spans->@*];
}

for my $client (@clients) {
  describe "Sentry::Integration::Redis with $client" => sub {
    my $clock;
    my ($redis, $span);

    my $db = sub ($description, %data) {
      return {
        'db.system.name'    => 'redis',
        'db.driver.name'    => $client,
        'db.operation.name' => $description =~ s/ .*//r,
        'db.query.text'     => $description,
        'db.namespace'      => '0',
        'server.address'    => $host,
        'server.port'       => $port,
        %data,
      };
    };
    my $peer
      = { 'network.peer.address' => $host, 'network.peer.port' => $port, };

    before each => sub {
      $clock = Sentry::Test::Clock->freeze(EPOCH);
      $init->();
      $redis = $client->new(server => $server->address);
      $redis->flushdb;
      Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
      $span = Sentry::Tracing::Span->new;
      Sentry::Scope->get_current_scope->set_span($span);
    };

    after each => sub { $clock->unfreeze };

    it 'records commands with their key, never values' => sub {
      $redis->set('user:1', 'secret');
      $redis->get('user:1');

      is_deeply [tree($span), breadcrumbs()],
        [
          [
            [
              'db.redis',
              q{SET 'user:*' [Filtered]},
              $db->(q{SET 'user:*' [Filtered]}),
              undef, []
            ],
            ['db.redis', q{GET 'user:*'}, $db->(q{GET 'user:*'}), undef, []],
          ],
          [
            {
              timestamp => EPOCH,
              type      => 'query',
              category  => 'redis',
              message   => q{SET 'user:*' [Filtered]},
              data      => { 'db.operation' => 'SET' },
            },
            {
              timestamp => EPOCH,
              type      => 'query',
              category  => 'redis',
              message   => q{GET 'user:*'},
              data      => { 'db.operation' => 'GET' },
            },
          ]
        ];
    };

    it 'filters credentials and shortens long commands' => sub {
      eval { $redis->auth('secret') };
      $redis->mget(map {"k$_"} 1 .. 12);

      is_deeply [map { $_->description } $span->spans->@*],
        ['AUTH [Filtered]', q{MGET 'k1'} . ' [Filtered]' x 9,];
    };

    it 'records the database' => sub {
      $redis->select(3);
      $redis->get('user:1');

      is_deeply [map { $_->data->{'db.namespace'} } $span->spans->@*],
        ['0', '3'];
    };

    it 'records commands of several words' => sub {
      $redis->client_setname('worker');
      eval { $redis->object('encoding', 'user:1') };

      is_deeply [map { [$_->description, $_->data->{'db.operation.name'}] }
          $span->spans->@*],
        [
          [q{CLIENT SETNAME 'worker'},  'CLIENT SETNAME'],
          [q{OBJECT ENCODING 'user:*'}, 'OBJECT ENCODING'],
        ];
    };

    it 'keeps the calling context and replies' => sub {
      $redis->set('cache:a', 1);
      $redis->set('cache:c', 2);
      my @list   = $redis->mget('cache:a', 'cache:b');
      my $scalar = $redis->mget('cache:a', 'cache:b');
      my @keys   = $redis->keys('cache:*');
      my $info   = $redis->info;

      is_deeply [
        \@list, $scalar, \@keys,
        $info->{redis_version},
        [map { $_->status } $span->spans->@*]
        ],
        [[1, undef], [1, undef], ['cache:a', 'cache:c'], '7.0.0',
          [(undef) x 6]];
    };

    it 'leaves $@ of an earlier eval alone' => sub {
      my $errsv = do {
        local $@;
        eval { die "earlier\n" };
        $redis->get('user:1');
        $redis->get('user:1', sub { });
        $redis->wait_all_responses;
        $@;
      };

      is $errsv, "earlier\n";
    };

    # Redis croaks, Redis::Fast confesses: either names the application's
    # line as first outside the client, as without the SDK
    it 'marks failing commands and keeps their errors' => sub {
      $redis->set('other', 'text');
      my $line  = __LINE__ + 1;
      my $error = eval { $redis->incr('other'); 1 } ? undef : $@;
      my ($at)
        = grep { !m{/Redis(?:/Fast)?\.pm } } $error =~ /\bat (\S+ line \d+)/g;

      is_deeply [
        !!($error =~ /\A\[incr\] ERR value is not an integer/),
        $at, [map { $_->status } $span->spans->@*]
        ],
        [!!1, "@{[__FILE__]} line $line", [undef, 'internal_error']];
    };

    it 'records MULTI and EXEC' => sub {
      $redis->multi;
      $redis->set('other', 1);
      my @replies = $redis->exec;

      is_deeply [\@replies, [map { $_->description } $span->spans->@*]],
        [['OK'], ['MULTI', q{SET 'other' [Filtered]}, 'EXEC']];
    };

    describe 'with callbacks' => sub {
      it 'ends the spans when the reply arrives' => sub {
        my @replies;
        $redis->set('other', 'text', sub (@reply) { push @replies, \@reply });
        $redis->incr('other', sub (@reply) { push @replies, \@reply });
        my $before = [map { defined $_->timestamp } $span->spans->@*];
        $redis->wait_all_responses;

        is_deeply [
          $before,
          [
            map { [$_->description, $_->status, defined $_->timestamp] }
              $span->spans->@*
          ],
          [map { [$_->[0], defined $_->[1]] } @replies],
          ],
          [
            [!!0, !!0],
            [
              [q{SET 'other' [Filtered]}, undef,            1],
              [q{INCR 'other'},           'internal_error', 1],
            ],
            [['OK', !!0], [undef, !!1]],
          ];
      };

      it 'ends the spans when sending dies' => sub {
        my $error = eval {
          $redis->set('other', "\x{263a}", sub { });
          1;
        } ? undef : $@;

        is_deeply [
          $error =~ /\Acommand sent is not an octet sequence/ ? 1 : $error,
          [map { [$_->status, defined $_->timestamp] } $span->spans->@*]
          ],
          [1, [['internal_error', 1]]];
      };

      # E.g. the connection is lost before the replies arrive
      it 'ends the spans as failed when the callback is never called' => sub {
        $redis->set('other', 'text', sub (@) { });
        undef $redis;

        is_deeply [
          map { [$_->description, $_->status, defined $_->timestamp] }
            $span->spans->@*
        ], [[q{SET 'other' [Filtered]}, 'internal_error', 1]];
      };

      it 'calls them without span' => sub {
        Sentry::Scope->get_current_scope->set_span(undef);
        my @replies;
        $redis->set('other', 'text', sub (@reply) { push @replies, \@reply });
        $redis->wait_all_responses;

        is_deeply [\@replies, scalar breadcrumbs()->@*], [[['OK', undef]], 1];
      };
    };

    describe 'cache_prefixes' => sub {
      before each => sub {
        $init->(cache_prefixes => ['cache:']);
        Sentry::Scope->get_current_scope->set_span($span);
      };

      it 'adds cache spans around the commands on cache keys' => sub {
        $redis->set('cache:a', 'hello');
        $redis->setex('cache:b', 60, 'hi');
        $redis->get('cache:a');
        $redis->get('cache:c');
        $redis->mget('cache:a', 'cache:c');
        $redis->del('cache:a', 'cache:c');
        $redis->del('cache:c');
        $redis->get('other');

        my $cache = sub ($op, $keys, $query, %data) {
          return [
            $op,
            join(', ', @$keys),
            {
              'cache.key'     => $keys,
              'db.query.text' => $query,
              %$peer, %data
            },
            undef,
          ];
        };
        is_deeply tree($span),
          [
            [
              $cache->(
                'cache.put', ['cache:a'], q{SET 'cache:a' [Filtered]},
                'cache.write'     => true,
                'cache.item_size' => 5
              )->@*,
              [[
                'db.redis',
                q{SET 'cache:a' [Filtered]},
                $db->(q{SET 'cache:a' [Filtered]}),
                undef, []
              ]]
            ],
            [
              $cache->(
                'cache.put', ['cache:b'],
                q{SETEX 'cache:b' [Filtered] [Filtered]},
                'cache.write'     => true,
                'cache.item_size' => 2
              )->@*,
              [[
                'db.redis',
                q{SETEX 'cache:b' [Filtered] [Filtered]},
                $db->(q{SETEX 'cache:b' [Filtered] [Filtered]}),
                undef, []
              ]]
            ],
            [
              $cache->(
                'cache.get', ['cache:a'], q{GET 'cache:a'},
                'cache.hit'       => true,
                'cache.item_size' => 5
              )->@*,
              [[
                'db.redis',
                q{GET 'cache:a'},
                $db->(q{GET 'cache:a'}),
                undef, []
              ]]
            ],
            [
              $cache->(
                'cache.get',      ['cache:c'],
                q{GET 'cache:c'}, 'cache.hit' => false
              )->@*,
              [[
                'db.redis',
                q{GET 'cache:c'},
                $db->(q{GET 'cache:c'}),
                undef, []
              ]]
            ],
            [
              $cache->(
                'cache.get', ['cache:a', 'cache:c'],
                q{MGET 'cache:a' [Filtered]},
                'cache.hit'       => true,
                'cache.item_size' => 5
              )->@*,
              [[
                'db.redis',
                q{MGET 'cache:a' [Filtered]},
                $db->(q{MGET 'cache:a' [Filtered]}),
                undef, []
              ]]
            ],
            [
              $cache->(
                'cache.remove',
                ['cache:a', 'cache:c'],
                q{DEL 'cache:a' [Filtered]},
                'cache.write' => true
              )->@*,
              [[
                'db.redis',
                q{DEL 'cache:a' [Filtered]},
                $db->(q{DEL 'cache:a' [Filtered]}),
                undef, []
              ]]
            ],
            [
              $cache->(
                'cache.remove',   ['cache:c'],
                q{DEL 'cache:c'}, 'cache.write' => false
              )->@*,
              [[
                'db.redis',
                q{DEL 'cache:c'},
                $db->(q{DEL 'cache:c'}),
                undef, []
              ]]
            ],
            ['db.redis', q{GET 'other'}, $db->(q{GET 'other'}), undef, []],
          ];
      };

      it 'records whether a conditional write happened' => sub {
        $redis->set('cache:a', 1, 'NX');
        $redis->set('cache:a', 2, 'NX');

        is_deeply [map { $_->data->{'cache.write'} } $span->spans->@*],
          [true, false];
      };

      it 'records nothing about the cache for failed commands' => sub {
        eval { $redis->get('cache:fail') };
        $redis->get('cache:fail', sub { });
        $redis->wait_all_responses;

        is_deeply [map { [$_->op, $_->data, $_->status] } $span->spans->@*],
          [
            map { [
              'cache.get',
              {
                'cache.key'     => ['cache:fail'],
                'db.query.text' => q{GET 'cache:fail'},
                %$peer
              },
              'internal_error'
            ] } 1 .. 2
          ];
      };

      it 'knows no write of SET with NX and GET' => sub {
        $redis->set('cache:a', 1, 'GET');
        $redis->set('cache:a', 1, 'NX', 'GET');

        is_deeply [map { $_->data->{'cache.write'} } $span->spans->@*],
          [true, undef];
      };

      it 'records non-blocking commands' => sub {
        $redis->set('cache:a', 'hello', sub { });
        $redis->get('cache:a', sub { });
        $redis->wait_all_responses;

        is_deeply [
          map { [
            $_->op,             $_->data->{'cache.hit'},
            $_->spans->[0]->op, $_->origin,
            $_->spans->[0]->origin
          ] } $span->spans->@*
          ],
          [
            ['cache.put', undef, 'db.redis', ('auto.db.redis') x 2],
            ['cache.get', true,  'db.redis', ('auto.db.redis') x 2]
          ];
      };
    };

    it 'records no spans without an active span' => sub {
      Sentry::Scope->get_current_scope->set_span(undef);
      $redis->get('user:1');

      is_deeply [tree($span), [map { $_->{message} } breadcrumbs()->@*]],
        [[], [q{GET 'user:*'}]];
    };

    it 'is inactive when the client does not use it' => sub {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(_options => { default_integrations => 0 }));
      $redis->get('user:1');

      is_deeply [tree($span), breadcrumbs()], [[], []];
    };
  };
}

runtests;
