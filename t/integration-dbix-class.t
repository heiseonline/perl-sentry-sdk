use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'DBIx::Class not installed' if !eval {
    require DBIx::Class::Core;
    require DBIx::Class::Schema;
    1;
  };
}

use DBI;
use Fixture::DBIxClass;
use Local::Client qw(init_db_client);
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::Integration::DBI;
use Sentry::Integration::DBIxClass;
use Sentry::Integration::DieHandler;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Transport::Memory;

# The spans sent below the span with the given id, in the order they ended
sub children_of($id, $spans = sent_spans()) {
  return [grep { ($_->{parent_span_id} // '') eq $id } $spans->@*];
}
use Try::Tiny;

## no critic (Modules::ProhibitMultiplePackages)
{
  package Local::Schema::Result::User;
  use parent -norequire, 'DBIx::Class::Core';
  __PACKAGE__->table('users');
  __PACKAGE__->add_columns(
    id => { data_type => 'integer', is_auto_increment => 1 },
    name => { data_type => 'text' },
  );
  __PACKAGE__->set_primary_key('id');
  __PACKAGE__->has_many(posts => 'Local::Schema::Result::Post', 'user_id');

  package Local::Schema::Result::Post;
  use parent -norequire, 'DBIx::Class::Core';
  __PACKAGE__->table('posts');
  __PACKAGE__->add_columns(qw(id user_id title));
  __PACKAGE__->set_primary_key('id');
  __PACKAGE__->belongs_to(user => 'Local::Schema::Result::User', 'user_id');

  package Local::Schema;
  use parent -norequire, 'DBIx::Class::Schema';
  __PACKAGE__->register_class(User => 'Local::Schema::Result::User');
  __PACKAGE__->register_class(Post => 'Local::Schema::Result::Post');

  sub touch($schema) {
    $schema->storage->dbh_do(sub ($storage, $dbh) {
      $dbh->do(q{UPDATE users SET name = name});
    });
    return;
  }

  sub fail($schema) {
    touch($schema);
    die "failed\n";
  }

  # The messages of failing statements, from here: the same with the SDK
  sub failures($class, $schema) {
    my $users = $schema->resultset('User');
    $users->search({ id => 1 })->delete;
    $users->create({ id => 1, name => 'jane' });
    return [
      map {
        eval {
          $_->();
          1;
        }
          ? undef
          : "$@"
      } sub { $users->create({ id => 1, name => 'john' }) },
        sub {
          $schema->storage->dbh_do(sub ($storage, $dbh) {
            $dbh->do('SELECT * FROM nope');
          });
        },
        sub { $schema->txn_do(sub { $users->search({ nope => 1 })->all }) },
    ];
  }
}
## use critic

my $Unpatched_failures = do {
  my $schema = Local::Schema->connect('dbi:SQLite::memory:');
  $schema->storage->dbh_do(sub ($storage, $dbh) {
    $dbh->do('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)');
  });
  Local::Schema->failures($schema);
};

$_->new->setup_once
  for qw(Sentry::Integration::DBI Sentry::Integration::DBIxClass);

describe 'Sentry::Integration::DBIxClass' => sub {
  my ($schema, $span);

  before each => sub {
    $schema = Local::Schema->connect('dbi:SQLite::memory:');
    $schema->storage->dbh_do(sub ($storage, $dbh) {
      $dbh->do('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)');
      $dbh->do(
        'CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INT,' .
          ' title TEXT)',
      );
    });

    fresh_scopes();
    init_db_client(
      traces_sample_rate => 1,
      transport => Sentry::Transport::Memory->new,
    );
    $span = start_root_span();
  };

  my $recorded = sub {
    return [
      map {
        my %data = $_->{attributes}->%*;
        [
          $data{'sentry.origin'},
          $_->{name} =~ s/\s.*//sr,
          {
            map { ($_ => $data{$_}) }
              grep { /^db\.collection\.name\z/ }
              keys %data,
          },
        ];
      } children_of($span->span_id)->@*,
    ];
  };

  it 'names the table of the result source of statements' => sub {
    my $users = $schema->resultset('User');
    my $user = $users->create({ name => 'jane' });
    my @found = $users->search({ name => 'jane' })->all;
    $user->update({ name => 'john' });
    $schema
      ->resultset('Post')
      ->search({ 'user.name' => 'john' }, { join => 'user' })
      ->all;
    $user->delete;

    my $users_source = { 'db.collection.name' => 'users' };
    my $posts_source = { 'db.collection.name' => 'posts' };
    is_deeply $recorded->(), [
      ['auto.db.dbix_class', 'INSERT', $users_source],
      ['auto.db.dbix_class', 'SELECT', $users_source],
      ['auto.db.dbix_class', 'UPDATE', $users_source],
      ['auto.db.dbix_class', 'SELECT', $posts_source],
      # The cascading delete of has_many looks for posts, in a transaction
      ['auto.db.dbi', 'BEGIN', {}],
      ['auto.db.dbix_class', 'DELETE', $users_source],
      ['auto.db.dbix_class', 'SELECT', $posts_source],
      ['auto.db.dbi', 'COMMIT', {}],
    ];
  };

  # Where SQLite may read a double-quoted word as string, it is hidden: the
  # unqualified column of the condition
  it 'keeps the names DBIx::Class quotes with quote_names' => sub {
    my $quoted = Local::Schema->connect('dbi:SQLite::memory:', '', '', {
      quote_names => 1,
    });
    $quoted->storage->dbh_do(sub ($storage, $dbh) {
      $dbh->do('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)');
    });
    $quoted->resultset('User')->search({ name => 'jane' })->all;

    my ($select) =
      grep { $_->{name} =~ /\ASELECT/ } children_of($span->span_id)->@*;
    my $sql =
      'SELECT "me"."id", "me"."name" FROM "users" "me"' . ' WHERE ( ? = ? )';
    is_deeply [$select->{name}, attributes_of($select)],
      [
        $sql,
        {
          'db.system.name' => 'sqlite',
          'db.driver.name' => 'DBD::SQLite',
          'db.namespace' => ':memory:',
          'db.operation.name' => 'SELECT',
          'db.query.text' => $sql,
          'db.collection.name' => 'users',
          'sentry.domain' => ',users,',
        },
      ];
  };

  it 'names the table of bulk inserts' => sub {
    $schema->resultset('User')->populate([['name'], ['jane'], ['john']]);

    # Including its transaction
    is_deeply
      [map { [$_->[1], $_->[2]{'db.collection.name'}] } $recorded->()->@*],
      [map { [$_, 'users'] } qw(BEGIN INSERT INSERT COMMIT)];
  };

  it 'leaves statements run by DBI alone' => sub {
    $schema->storage->dbh_do(sub ($storage, $dbh) {
      $dbh->do('DELETE FROM users');
    });

    is_deeply $recorded->(), [['auto.db.dbi', 'DELETE', {}]];
  };

  # It prefixes them with the subroutine of DBIx::Class that failed and
  # names the application's statement, as without the SDK, recording or not
  it 'leaves the messages of its errors as they are' => sub {
    my %messages;
    for my $recording (0, 1) {
      Sentry::Scope->get_current_scope->set_span($recording ? $span : undef);
      $messages{$recording} = Local::Schema->failures($schema);
    }

    is_deeply \%messages, {
      0 => $Unpatched_failures,
      1 => $Unpatched_failures,
    };
  };

  # DBIx::Class's HandleError throws the errors of DBI as its exceptions,
  # which would be one type for all of them
  describe 'error types' => sub {
    my $users;

    before each => sub {
      $SIG{__DIE__} = undef;
      Sentry::Integration::DieHandler->new->setup_once;
      $users = $schema->resultset('User');
      $users->create({ id => 1, name => 'jane' });
    };

    after each => sub { $SIG{__DIE__} = undef };

    my $error_of = sub ($code) {
      return eval {
        $code->();
        1;
      }
        ? undef
        : $@;
    };

    my $type_of = sub ($error) {
      my ($exception) =
        reverse Sentry::Internal::Client::Cores->current->event_from_exception(
          $error,
        )->{exception}{values}->@*;
      return $exception->{type};
    };

    my $with_state = sub ($state) {
      $schema->storage->dbh->{HandleSetErr} = sub {
        $_[3] = $state;
        return 0;
      };
    };

    my $duplicate = sub { $users->create({ id => 1, name => 'john' }) };
    my $syntax = sub {
      $schema->storage->dbh_do(sub ($storage, $dbh) { $dbh->do('SELEKT 1') });
    };

    it 'name the error of DBI an exception stands for' => sub {
      my @types = map { $type_of->($error_of->($_)) } $duplicate, $syntax;
      $with_state->('42000');
      push @types, $type_of->($error_of->($syntax));

      is_deeply \@types, [
        'DBIx::Class::Exception[SQLite:19]',
        'DBIx::Class::Exception[SQLite:1]',
        'DBIx::Class::Exception[42000]',
      ];
    };

    it 'leave the own exceptions of DBIx::Class alone' => sub {
      my @errors = map { $error_of->($_) } (
        sub { $users->search_related('nope')->all },
        sub { $schema->resultset('Nope') },

        # Thrown for an error of DBI, but not standing for it
        sub {
          local $schema->storage->dbh->{HandleError} = sub (@) {
            $schema->throw_exception('refused');
          };
          $syntax->();
        },
      );

      is_deeply [map { $type_of->($_) } @errors],
        [('DBIx::Class::Exception') x 3];
    };

    # DBIx::Class names the place outside of it without the final dot
    it 'are titled without the place they name' => sub {
      my ($exception) =
        reverse Sentry::Internal::Client::Cores->current->event_from_exception(
          $error_of->($duplicate),
        )->{exception}{values}->@*;

      is $exception->{value},
        'DBIx::Class::Storage::DBI::_dbh_execute(): DBI Exception: ' .
          'DBD::SQLite::st execute failed: UNIQUE constraint failed: ' .
          'users.id [for Statement "INSERT INTO users ( id, name) VALUES ' .
          q{( ?, ? )" with ParamValues: 1=1, 2='john']};
    };

    it 'leave the exception the application gets as it was' => sub {
      my $error = $error_of->($duplicate);

      is_deeply [ref $error, [keys %$error], "$error" =~ /UNIQUE constraint/],
        ['DBIx::Class::Exception', ['msg'], 1];
    };
  };

  describe 'transactions' => sub {
    my $file = $INC{'Fixture/DBIxClass.pm'};
    my $UPDATE = 'UPDATE users SET name = name';

    # [op, name, origin, status, children] of each span below the one with
    # the given id, in the order they ended
    my $tree;
    $tree = sub ($id, $spans = sent_spans()) {
      return [
        map {
          [
            $_->{attributes}->@{qw(sentry.op)},
            $_->{name},
            $_->{attributes}{'sentry.origin'},
            $_->{status},
            $tree->($_->{span_id}, $spans),
          ]
        } children_of($id, $spans)->@*,
      ];
    };
    my $operation = sub ($sql, $origin = 'auto.db.dbi', $status = 'ok') {
      return ['db', $sql, $origin, $status, []];
    };
    my $statement = ['db', $UPDATE, 'auto.db.dbi', 'ok', []];
    my $update = sub (@) {
      $schema->storage->dbh_do(sub ($storage, $dbh) { $dbh->do($UPDATE) });
      return wantarray ? 'list' : 'scalar';
    };

    before each => sub { $schema->storage->auto_savepoint(1) };

    it 'records txn_do as a span of its statements' => sub {
      my @results = (
        [$schema->txn_do(sub (@args) { ($update->(), @args) }, 42)],
        scalar $schema->txn_do($update),
      );

      is_deeply [\@results, $tree->($span->span_id)],
        [
          [['list', 42], 'scalar'],
          [
            [
              'db.sql.transaction',
              'txn_do',
              'auto.db.dbix_class',
              'ok',
              [$operation->('BEGIN'), $statement, $operation->('COMMIT')],
            ],
            [
              'db.sql.transaction',
              'txn_do',
              'auto.db.dbix_class',
              'ok',
              [$operation->('BEGIN'), $statement, $operation->('COMMIT')],
            ],
          ],
        ];
    };

    it 'gives its span the database and the name of the code' => sub {
      $schema->txn_do(\&Local::Schema::touch, $schema);

      is_deeply
        [
          map { [$_->{name}, attributes_of($_)] } children_of(
            $span->span_id,
          )->@*,
        ],
        [
          [
            'Local::Schema::touch',
            {
              'db.system.name' => 'sqlite',
              'db.driver.name' => 'DBD::SQLite',
              'db.namespace' => ':memory:',
            },
          ],
        ];
    };

    it 'records savepoints of nested transactions' => sub {
      $schema->txn_do(sub {
        $schema->txn_do($update);
        eval { $schema->txn_do(sub { die "inner\n" }) };
      });

      my $svp = sub ($sql) { $operation->($sql, 'auto.db.dbix_class') };
      is_deeply $tree->($span->span_id), [
        [
          'db.sql.transaction',
          'txn_do',
          'auto.db.dbix_class',
          'ok',
          [
            $operation->('BEGIN'),
            [
              'db.sql.transaction',
              'txn_do',
              'auto.db.dbix_class',
              'ok',
              [
                $svp->('SAVEPOINT savepoint_0'),
                $statement,
                $svp->('RELEASE SAVEPOINT savepoint_0'),
              ],
            ],
            [
              'db.sql.transaction',
              'txn_do',
              'auto.db.dbix_class',
              'error',
              [
                $svp->('SAVEPOINT savepoint_0'),
                $svp->('ROLLBACK TO SAVEPOINT savepoint_0'),
                $svp->('RELEASE SAVEPOINT savepoint_0'),
              ],
            ],
            $operation->('COMMIT'),
          ],
        ],
      ];
    };

    it 'records savepoints by the name given' => sub {
      $schema->txn_do(sub {
        $schema->svp_begin('import');
        $schema->svp_begin;
        $schema->svp_rollback('import');
        $schema->svp_release('import');
      });

      my $spans = sent_spans();
      is_deeply
        [
          map { $_->{name} } children_of(
            children_of($span->span_id, $spans)->[0]{span_id},
            $spans,
          )->@*,
        ],
        [
          'BEGIN',
          'SAVEPOINT import',
          'SAVEPOINT savepoint_1',
          'ROLLBACK TO SAVEPOINT import',
          'RELEASE SAVEPOINT import',
          'COMMIT',
        ];
    };

    it 'records transactions without code' => sub {
      $schema->txn_begin;
      $update->();
      $schema->txn_commit;
      eval {
        my $guard = $schema->txn_scope_guard;
        $update->();
        die "failed\n";
      };
      my $error = $@;
      {
        my $guard = $schema->txn_scope_guard;
        $guard->commit;
      }

      is_deeply [$error, $tree->($span->span_id)],
        [
          "failed\n",
          [
            $operation->('BEGIN'),
            $statement,
            $operation->('COMMIT'),
            $operation->('BEGIN'),
            $statement,
            $operation->('ROLLBACK'),
            $operation->('BEGIN'),
            $operation->('COMMIT'),
          ],
        ];
    };

    it 'leaves the exceptions of the code to the application' => sub {
      my $transport = Sentry::Transport::Memory->new;
      Sentry::SDK->init({
        transport => $transport,
        traces_sample_rate => 1,
        default_integrations => 0,
        integrations => [
          Sentry::Integration::DBI->new,
          Sentry::Integration::DBIxClass->new,
        ],
      });
      my $error;
      Sentry::SDK->with_scope(sub ($scope) {
        my $root = Sentry::SDK->start_span({
          name => 'job',
          parent_span => undef,
        });
        try {
          Fixture::DBIxClass::in_transaction($schema, \&Local::Schema::fail);
        } catch {
          $error = $_;
        };
        $root->end;
      });

      is_deeply
        [
          "$error",
          $transport->events,
          [
            map { [$_->{name}, $_->{status}] }
              grep { !$_->{is_segment} }
              $transport->spans->@*,
          ],
        ],
        [
          "{UNKNOWN}: failed at $file line 8\n",
          [],
          [
            ['BEGIN', 'ok'],
            [$UPDATE, 'ok'],
            ['ROLLBACK', 'ok'],

            # DBIx::Class checks whether the connection failed
            ['SELECT * FROM sqlite_master LIMIT ?', 'ok'],
            ['Local::Schema::fail', 'error'],
          ],
        ];
    };

    # DBIx::Class reports them at the first frame outside of its code
    it 'leaves the application the location of failing statements' => sub {
      my $users = $schema->resultset('User');
      my $jane = { id => 1, name => 'jane' };
      $users->create($jane);
      my $error = eval { Fixture::DBIxClass::create($users, $jane) }
        ? undef
        : "$@";
      my $txn_error = eval {
        Fixture::DBIxClass::create_in_transaction($schema, $users, $jane);
      }
        ? undef
        : "$@";

      is_deeply
        [map { s/.*UNIQUE.* at (\S+ line \d+)\n\z/$1/sr } $error, $txn_error],
        ["$file line 12", "$file line 16"];
    };
  };
};

runtests;
