use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Fixture::RedisCommands;
use Local::FakeServer;
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::Redis;
use Sentry::Internal::JSON qw(json_false json_true);
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

my @clients = grep { eval "require $_; 1" } qw(Redis Redis::Fast);
plan skip_all => 'Neither Redis nor Redis::Fast installed' if !@clients;

my $server = Local::FakeServer->redis;
my ($host, $port) = ('127.0.0.1', $server->port);

my $integration;

my $init = sub (%options) {
  fresh_scopes();
  my $pii = delete $options{send_default_pii};
  $integration = Sentry::Integration::Redis->new(%options);
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(options => {
      integrations => [$integration],
      traces_sample_rate => 1,
      transport => Sentry::Transport::Memory->new,
      send_default_pii => $pii,
    }),
  );
};
$init->();
Sentry::Integration::Redis->new->setup_once;

# The spans of a span, in the order they ended
sub children($span, $spans = sent_spans()) {
  my $id = "@{[ ref $span ? $span->span_id : $span ]}";
  return grep { ($_->{parent_span_id} // '') eq $id } $spans->@*;
}

# Spans as [op, name, attributes, status, [children]]
sub tree($span, $spans = sent_spans()) {
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        tree($_->{span_id}, $spans),
      ]
    } children($span, $spans),
  ];
}

for my $client (@clients) {
  describe "Sentry::Integration::Redis with $client" => sub {
    my $clock;
    my ($redis, $span);

    my $db = sub ($description, %data) {
      return {
        'db.system.name' => 'redis',
        'db.driver.name' => $client,
        'db.operation.name' => $description =~ s/ .*//r,
        'db.query.text' => $description,
        'db.namespace' => '0',
        'server.address' => $host,
        'server.port' => $port,
        %data,
      };
    };
    my $peer = {
      'network.peer.address' => $host,
      'network.peer.port' => $port,
    };
    my $breadcrumb = sub ($message) {
      return {
        timestamp => EPOCH,
        type => 'query',
        category => 'redis',
        message => $message,
        data => { 'db.operation.name' => $message =~ s/ .*//r },
      };
    };

    before each => sub {
      $clock = Sentry::Test::Clock->freeze(EPOCH);
      $init->();
      $redis = $client->new(server => $server->address);
      $redis->flushdb;
      Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
      $span = start_root_span();
    };

    after each => sub { $clock->unfreeze };

    it 'records commands with their key, never values' => sub {
      $redis->set('user:1', 'secret');
      $redis->get('user:1');

      is_deeply [tree($span), breadcrumbs()],
        [
          [
            [
              'db.query',
              q{SET 'user:*' [Filtered]},
              $db->(q{SET 'user:*' [Filtered]}),
              'ok',
              [],
            ],
            ['db.query', q{GET 'user:*'}, $db->(q{GET 'user:*'}), 'ok', []],
          ],
          [
            $breadcrumb->(q{SET 'user:*' [Filtered]}),
            $breadcrumb->(q{GET 'user:*'}),
          ],
        ];
    };

    # Span names are not scrubbed on the server
    it 'records ids of keys with send_default_pii, not in names' => sub {
      $init->(send_default_pii => 1, cache_prefixes => ['session:']);
      Sentry::Scope->get_current_scope->set_span($span);
      $redis->get('user:4711');
      $redis->get('session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60');

      my $session = q{GET 'session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60'};
      is_deeply [tree($span), breadcrumbs()],
        [
          [
            ['db.query', q{GET 'user:*'}, $db->(q{GET 'user:4711'}), 'ok', []],
            [
              'cache.get',
              'session:*',
              {
                'cache.key' => ['session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60'],
                'cache.hit' => json_false,
                'db.query.text' => $session,
                %$peer,
              },
              'ok',
              [['db.query', q{GET 'session:*'}, $db->($session), 'ok', []]],
            ],
          ],
          [$breadcrumb->(q{GET 'user:4711'}), $breadcrumb->($session)],
        ];
    };

    # Spec: foundations/data-scrubbing/#parameterization-in-the-sdk
    it 'leaves the parameterized command as it is' => sub {
      $redis->get('Basic dXNlcjpwYXNz');

      is_deeply
        [
          map { [$_->{name}, $_->{attributes}{'db.query.text'}] } children(
            $span,
          ),
        ],
        [[(q{GET 'Basic dXNlcjpwYXNz'}) x 2]];
    };

    it 'filters credentials and shortens long commands' => sub {
      eval { $redis->auth('secret') };
      $redis->mget(map { "k$_" } 1 .. 12);

      is_deeply [map { $_->{name} } children($span)],
        ['AUTH [Filtered]', q{MGET 'k1'} . ' [Filtered]' x 9];
    };

    it 'records the database' => sub {
      $redis->select(3);
      $redis->get('user:1');

      is_deeply [map { $_->{attributes}{'db.namespace'} } children($span)],
        ['0', '3'];
    };

    it 'records commands of several words' => sub {
      $redis->client_setname('worker');
      eval { $redis->object('encoding', 'user:1') };

      is_deeply
        [
          map { [$_->{name}, $_->{attributes}{'db.operation.name'}] } children(
            $span,
          ),
        ],
        [
          [q{CLIENT SETNAME 'worker'}, 'CLIENT SETNAME'],
          [q{OBJECT ENCODING 'user:*'}, 'OBJECT ENCODING'],
        ];
    };

    it 'keeps the calling context and replies' => sub {
      $redis->set('cache:a', 1);
      $redis->set('cache:c', 2);
      my @list = $redis->mget('cache:a', 'cache:b');
      my $scalar = $redis->mget('cache:a', 'cache:b');
      my @keys = $redis->keys('cache:*');
      my $info = $redis->info;

      is_deeply
        [
          \@list,
          $scalar,
          \@keys,
          $info->{redis_version},
          [map { $_->{status} } children($span)],
        ],
        [[1, undef], [1, undef], ['cache:a', 'cache:c'], '7.0.0', [('ok') x 6]];
    };

    it 'leaves $@ of an earlier eval alone' => sub {
      my $errsv = do {
        local $@;
        eval { die "earlier\n" };
        $redis->get('user:1');
        $redis->get('user:1', sub {});
        $redis->wait_all_responses;
        $@;
      };

      is $errsv, "earlier\n";
    };

    # Redis croaks, Redis::Fast confesses: either names the application's
    # line as first outside the client, as without the SDK
    it 'marks failing commands and keeps their errors' => sub {
      $redis->set('other', 'text');
      my $error = eval {
        Fixture::RedisCommands::increment($redis, 'other');
        1;
      }
        ? undef
        : $@;
      my ($at) =
        grep { !m{/Redis(?:/Fast)?\.pm } } $error =~ /\bat (\S+ line \d+)/g;

      is_deeply
        [
          !!($error =~ /\A\[incr\] ERR value is not an integer/),
          $at,
          [map { $_->{status} } children($span)],
        ],
        [!!1, "$INC{'Fixture/RedisCommands.pm'} line 10", ['ok', 'error']];
    };

    it 'records MULTI and EXEC' => sub {
      $redis->multi;
      $redis->set('other', 1);
      my @replies = $redis->exec;

      is_deeply [\@replies, [map { $_->{name} } children($span)]],
        [['OK'], ['MULTI', q{SET 'other' [Filtered]}, 'EXEC']];
    };

    describe 'with callbacks' => sub {
      it 'ends the spans when the reply arrives' => sub {
        my @replies;
        $redis->set('other', 'text', sub (@reply) { push @replies, \@reply });
        $redis->incr('other', sub (@reply) { push @replies, \@reply });
        my $before = [children($span)];
        $redis->wait_all_responses;

        is_deeply
          [
            $before,
            [
              map {
                [$_->{name}, $_->{status}, defined $_->{end_timestamp}]
              } children($span),
            ],
            [map { [$_->[0], defined $_->[1]] } @replies],
          ],
          [
            [],
            [
              [q{SET 'other' [Filtered]}, 'ok', !!1],
              [q{INCR 'other'}, 'error', !!1],
            ],
            [['OK', !!0], [undef, !!1]],
          ];
      };

      it 'ends the spans when sending dies' => sub {
        my $error = eval {
          $redis->set('other', "\x{263a}", sub {});
          1;
        }
          ? undef
          : $@;

        is_deeply
          [
            $error =~ /\Acommand sent is not an octet sequence/ ? 1 : $error,
            [
              map { [$_->{status}, defined $_->{end_timestamp}] } children(
                $span,
              ),
            ],
          ],
          [1, [['error', !!1]]];
      };

      # E.g. the connection is lost before the replies arrive
      it 'ends the spans as failed when the callback is never called' => sub {
        $redis->set('other', 'text', sub (@) {});
        undef $redis;

        is_deeply
          [
            map {
              [$_->{name}, $_->{status}, defined $_->{end_timestamp}]
            } children($span),
          ],
          [[q{SET 'other' [Filtered]}, 'error', !!1]];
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
              'cache.key' => $keys,
              'db.query.text' => $query,
              %$peer,
              %data,
            },
            'ok',
          ];
        };
        is_deeply tree($span), [
          [
            $cache->(
              'cache.put',
              ['cache:a'],
              q{SET 'cache:a' [Filtered]},
              'cache.write' => json_true,
              'cache.item_size' => 5,
            )->@*,
            [
              [
                'db.query',
                q{SET 'cache:a' [Filtered]},
                $db->(q{SET 'cache:a' [Filtered]}),
                'ok',
                [],
              ],
            ],
          ],
          [
            $cache->(
              'cache.put',
              ['cache:b'],
              q{SETEX 'cache:b' [Filtered] [Filtered]},
              'cache.write' => json_true,
              'cache.item_size' => 2,
              'cache.ttl' => 60,
            )->@*,
            [
              [
                'db.query',
                q{SETEX 'cache:b' [Filtered] [Filtered]},
                $db->(q{SETEX 'cache:b' [Filtered] [Filtered]}),
                'ok',
                [],
              ],
            ],
          ],
          [
            $cache->(
              'cache.get',
              ['cache:a'],
              q{GET 'cache:a'},
              'cache.hit' => json_true,
              'cache.item_size' => 5,
            )->@*,
            [['db.query', q{GET 'cache:a'}, $db->(q{GET 'cache:a'}), 'ok', []]],
          ],
          [
            $cache->(
              'cache.get',
              ['cache:c'],
              q{GET 'cache:c'},
              'cache.hit' => json_false,
            )->@*,
            [['db.query', q{GET 'cache:c'}, $db->(q{GET 'cache:c'}), 'ok', []]],
          ],
          [
            $cache->(
              'cache.get',
              ['cache:a', 'cache:c'],
              q{MGET 'cache:a' [Filtered]},
              'cache.hit' => json_true,
              'cache.item_size' => 5,
            )->@*,
            [
              [
                'db.query',
                q{MGET 'cache:a' [Filtered]},
                $db->(q{MGET 'cache:a' [Filtered]}),
                'ok',
                [],
              ],
            ],
          ],
          [
            $cache->(
              'cache.remove',
              ['cache:a', 'cache:c'],
              q{DEL 'cache:a' [Filtered]},
              'cache.write' => json_true,
            )->@*,
            [
              [
                'db.query',
                q{DEL 'cache:a' [Filtered]},
                $db->(q{DEL 'cache:a' [Filtered]}),
                'ok',
                [],
              ],
            ],
          ],
          [
            $cache->(
              'cache.remove',
              ['cache:c'],
              q{DEL 'cache:c'},
              'cache.write' => json_false,
            )->@*,
            [['db.query', q{DEL 'cache:c'}, $db->(q{DEL 'cache:c'}), 'ok', []]],
          ],
          ['db.query', q{GET 'other'}, $db->(q{GET 'other'}), 'ok', []],
        ];
      };

      # https://getsentry.github.io/sentry-conventions/attributes/cache/#cache-ttl:
      # seconds from the write, rounded up; none if unknown or never
      it 'records the time to live of writes' => sub {
        $redis->set('cache:a', 'v', 'EX', 10);
        $redis->set('cache:a', 'v', 'PX', 1500);
        $redis->set('cache:a', 'v', 'EXAT', EPOCH + 30);
        $redis->set('cache:a', 'v', 'PXAT', (EPOCH + 2) * 1000 + 1);
        $redis->set('cache:a', 'v', 'EXAT', EPOCH - 5);
        $redis->set('cache:a', 'v', 'KEEPTTL');
        $redis->set('cache:a', 'v');
        $redis->psetex('cache:a', 250, 'v');

        is_deeply [map { $_->{attributes}{'cache.ttl'} } children($span)],
          [10, 2, 30, 3, 0, undef, undef, 1];
      };

      it 'records whether a conditional write happened' => sub {
        $redis->set('cache:a', 1, 'NX');
        $redis->set('cache:a', 2, 'NX');

        is_deeply [map { $_->{attributes}{'cache.write'} } children($span)],
          [json_true, json_false];
      };

      it 'records nothing about the cache for failed commands' => sub {
        eval { $redis->get('cache:fail') };
        $redis->get('cache:fail', sub {});
        $redis->wait_all_responses;

        is_deeply
          [
            map {
              [$_->{attributes}{'sentry.op'}, attributes_of($_), $_->{status}]
            } children($span),
          ],
          [
            map {
              [
                'cache.get',
                {
                  'cache.key' => ['cache:fail'],
                  'db.query.text' => q{GET 'cache:fail'},
                  %$peer,
                },
                'error',
              ]
            } 1 .. 2,
          ];
      };

      it 'knows no write of SET with NX and GET' => sub {
        $redis->set('cache:a', 1, 'GET');
        $redis->set('cache:a', 1, 'NX', 'GET');

        is_deeply [map { $_->{attributes}{'cache.write'} } children($span)],
          [json_true, undef];
      };

      it 'records non-blocking commands' => sub {
        $redis->set('cache:a', 'hello', sub {});
        $redis->get('cache:a', sub {});
        $redis->wait_all_responses;

        my $spans = sent_spans();
        is_deeply
          [
            map {
              my ($db) = children($_->{span_id}, $spans);
              [
                $_->{attributes}{'sentry.op'},
                $_->{attributes}{'cache.hit'},
                $db->{attributes}{'sentry.op'},
                $_->{attributes}{'sentry.origin'},
                $db->{attributes}{'sentry.origin'},
              ];
            } children($span, $spans),
          ],
          [
            ['cache.put', undef, 'db.query', ('auto.db.redis') x 2],
            ['cache.get', json_true, 'db.query', ('auto.db.redis') x 2],
          ];
      };
    };

    it 'records no spans without an active span' => sub {
      Sentry::Scope->get_current_scope->set_span(undef);
      $redis->get('user:1');

      is_deeply [tree($span), breadcrumbs()],
        [[], [$breadcrumb->(q{GET 'user:*'})]];
    };

    it 'is inactive when the client does not use it' => sub {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(options => {
          default_integrations => 0,
          transport => Sentry::Transport::Memory->new,
        }),
      );
      $redis->get('user:1');

      is_deeply [tree($span), breadcrumbs()], [[], []];
    };
  };
}

# Redis::Fast keeps the server and database in C: without these methods,
# its spans would lack them
describe 'compatibility()' => sub {
  my $redis = Sentry::Integration::Redis->new;

  it 'needs the internals of Redis::Fast it reads' => sub {
    no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
    no warnings 'redefine';
    local *{'Redis::Fast::__connection_info'} = sub {};
    local *{'Redis::Fast::__get_data'};

    is_deeply
      [map { $redis->compatibility($_)->message } 'Redis::Fast', 'Redis'],
      ['missing methods: Redis::Fast::__get_data', undef];
  };
};

runtests;
