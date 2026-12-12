use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use DBI;
use Local::Match    qw(is_matching timestamp);
use Local::Mock     qw(spy);
use Local::Client   qw(init_db_client);
use Local::Mock     qw(spy);
use Local::Recorded qw(attributes_of sent_spans start_root_span);
use Local::Scopes   qw(fresh_scopes);
use Scalar::Util    qw(refaddr weaken);
use Sentry::Scope;
use Sentry::Integration::DBI;
use Sentry::Integration::DieHandler;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Transport::Memory;
use Sentry::Internal::Process ();

Sentry::Integration::DBI->new->setup_once;

# Mojolicious is optional
my $Has_mojolicious = eval { require Mojo::Exception; 1 };

# Like Mojolicious's die handler, which wraps strings in Mojo::Exception
# objects
sub install_wrapping_handler () {
  $SIG{__DIE__} = do {

    package Mojolicious;    ## no critic (Modules::ProhibitMultiplePackages)
    sub ($thrown) {
      die ref $thrown ? $thrown : Mojo::Exception->new($thrown);
    };
  };
  Sentry::Integration::DieHandler->new->setup_once;
}

my $INSERT = 'INSERT INTO users VALUES (?, ?)';

# A client keeping the spans it sends
sub init_client (%options) {
  init_db_client(
    traces_sample_rate => 1,
    transport          => Sentry::Transport::Memory->new,
    %options
  );
  return;
}

# The spans sent but the root, in the order they ended
sub children () {
  return [grep { !$_->{is_segment} } sent_spans()->@*];
}

# Leaves out the spans sent so far
sub forget_spans () {
  sent_spans();
  Sentry::Scope->get_client->transport->clear;
  return;
}

sub My::DBError::message ($self) { $self->{message} }

# A breadcrumb of a query, as the integration records it
sub query_crumb ($message, %fields) {
  return {
    type      => 'query',
    category  => 'query',
    message   => $message,
    timestamp => timestamp(),
    %fields,
  };
}

describe 'Sentry::Integration::DBI' => sub {
  my $dbh;
  my $span;

  before each => sub {
    $dbh = DBI->connect('dbi:SQLite::memory:', '', '',
      { RaiseError => 1, PrintError => 0 });
    $dbh->do('CREATE TABLE users (name TEXT, password TEXT)');

    fresh_scopes();
    init_client();
    $span = start_root_span();
  };

  my $recorded = sub {
    return [
      Sentry::Scope->get_isolation_scope->breadcrumbs,
      [
        map { [$_->{attributes}{'sentry.op'}, $_->{name}, attributes_of($_)] }
          children()->@*
      ],
    ];
  };

  it 'marks its spans as made by the integration' => sub {
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_deeply [map { $_->{attributes}{'sentry.origin'} } children()->@*],
      ['auto.db.dbi'];
  };

  it 'records statements without bind values by default' => sub {
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_matching $recorded->(),
      [
        [query_crumb($INSERT)],
        [[
          'db', $INSERT,
          {
            'db.system.name'    => 'sqlite',
            'db.driver.name'    => 'DBD::SQLite',
            'db.namespace'      => ':memory:',
            'db.operation.name' => 'INSERT',
            'db.query.text'     => $INSERT,
            'sentry.domain'     => ',users,',
          }
        ]]
      ];
  };

  it 'records bind values with record_sql_params' => sub {
    init_client(record_sql_params => 1);
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_matching [
      Sentry::Scope->get_isolation_scope->breadcrumbs,
      attributes_of(children()->[0])
      ],
      [
        [
          query_crumb(
            $INSERT,
            data => {
              'db.query.parameter.0' => 'jane',
              'db.query.parameter.1' => 'secret'
            }
          )
        ],
        {
          'db.system.name'       => 'sqlite',
          'db.driver.name'       => 'DBD::SQLite',
          'db.namespace'         => ':memory:',
          'db.operation.name'    => 'INSERT',
          'db.query.text'        => $INSERT,
          'db.query.parameter.0' => 'jane',
          'db.query.parameter.1' => 'secret',
          'sentry.domain'        => ',users,',
        },
      ];
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/
  describe 'literals' => sub {
    my $sql
      = q{SELECT name FROM users WHERE name = 'jane' AND rowid IN (1, 2) -- admin};
    my $parameterized
      = 'SELECT name FROM users WHERE name = ? AND rowid IN (?, ?)';
    my $span = sub ($text) {
      return [
        'db',
        $parameterized,
        {
          'db.system.name'            => 'sqlite',
          'db.driver.name'            => 'DBD::SQLite',
          'db.namespace'              => ':memory:',
          'db.operation.name'         => 'SELECT',
          'db.query.text'             => $text,
          'db.response.returned_rows' => 0,
          'sentry.domain'             => ',users,',
        }
      ];
    };

    it 'are replaced by ? without send_default_pii' => sub {
      my $rows = $dbh->selectall_arrayref($sql);

      is_matching $recorded->(),
        [[query_crumb($parameterized)], [$span->($parameterized)]];
    };

    it 'stay out of span names with send_default_pii' => sub {
      init_client(send_default_pii => 1);
      my $rows = $dbh->selectall_arrayref($sql);

      is_matching $recorded->(), [[query_crumb($sql)], [$span->($sql)]];
    };

    # Spec: foundations/data-scrubbing/#parameterization-in-the-sdk:
    # never scrubbed, unlike the statement as it is
    it 'leave the parameterized statement as it is' => sub {
      my $named
        = q{SELECT name AS `Basic dXNlcjpwYXNz` FROM users WHERE name = 'x'};
      my $parameterized_named
        = 'SELECT name AS `Basic dXNlcjpwYXNz` FROM users WHERE name = ?';
      my $scrubbed
        = q{SELECT name AS `Basic [Filtered]` FROM users WHERE name = 'x'};
      my $texts = sub ($pii) {
        init_client(send_default_pii => $pii);
        Sentry::Scope->get_isolation_scope->clear_breadcrumbs;
        my $rows = $dbh->selectall_arrayref($named);
        my ($span) = children()->@*;
        forget_spans();
        return [
          $span->{name},
          $span->{attributes}{'db.query.text'},
          Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{message},
        ];
      };

      is_deeply [$texts->(0), $texts->(1)],
        [
          [($parameterized_named) x 3],
          [$parameterized_named, $scrubbed, $scrubbed],
        ];
    };
  };

  it 'records the bind values of selectall_hashref after its attributes' =>
    sub {
      init_client(record_sql_params => 1);
      $dbh->selectall_hashref('SELECT ? AS k', 'k', {}, 42);

      is_deeply [map { $_->{attributes}{'db.query.parameter.0'} }
        children()->@*], [42];
    };

  it 'records one span for statements that run execute internally' => sub {
    $dbh->do($INSERT, undef, 'jane', 'secret');
    $dbh->selectall_arrayref('SELECT * FROM users');

    is_deeply [map { $_->{name} } children()->@*],
      [$INSERT, 'SELECT * FROM users'];
  };

  it 'takes the statement of a statement handle' => sub {
    my $sth = $dbh->prepare('SELECT name FROM users');
    $dbh->selectall_arrayref($sth);

    is_deeply [map { $_->{name} } children()->@*], ['SELECT name FROM users'];
  };

  it 'marks failing statements and rethrows' => sub {
    my $error = do {
      local $@;
      eval { $dbh->do('SELECT * FROM nope') };
      $@;
    };

    is_deeply [
      !!($error =~ /no such table/),
      map { [$_->{status}, defined $_->{end_timestamp}] } children()->@*
      ],
      [!!1, ['error', 1]];
  };

  it 'passes the arguments of do and select* to the driver as given' => sub {
    my %calls = (
      do                 => ['SELECT 1'],
      selectall_arrayref => ['SELECT 1'],
      selectall_hashref  => ['SELECT 1 AS k', 'k'],
      selectcol_arrayref => ['SELECT 1'],
      selectrow_array    => ['SELECT 1'],
      selectrow_arrayref => ['SELECT 1'],
      selectrow_hashref  => ['SELECT 1'],
    );
    my %seen;
    for my $method (sort keys %calls) {

      # Where the driver's method is defined: DBI caches which method of
      # the driver's class it calls, a spy installed later in the subclass
      # would see no calls
      no strict 'refs';
      my ($class)
        = grep { defined &{"${_}::$method"} } qw(DBD::SQLite::db DBD::_::db);
      $seen{$method} = spy($class, $method);
      $dbh->$method($calls{$method}->@*);
    }

    is_deeply {
      map { ($_ => $seen{$_}->calls) } keys %seen
    }, { map { ($_ => [[$dbh, $calls{$_}->@*]]) } keys %calls };
  };

  it 'leaves $@ of an earlier eval alone' => sub {
    my $errsv = do {
      local $@;
      eval { die "earlier\n" };
      $dbh->do($INSERT, undef, 'jane', 'secret');
      $dbh->prepare('SELECT 1')->execute;
      $@;
    };

    is_deeply [$errsv, scalar children()->@*], ["earlier\n", 2];
  };

  describe 'transactions' => sub {
    my %sqlite = (
      'db.system.name' => 'sqlite',
      'db.driver.name' => 'DBD::SQLite',
      'db.namespace'   => ':memory:',
    );
    my $operation = sub ($sql) {
      return ['db', $sql, { %sqlite, 'db.operation.name' => $sql }];
    };
    my $insert   = q{INSERT INTO users VALUES ('jane', 'secret')};
    my $inserted = [
      'db', $INSERT,
      {
        %sqlite,
        'db.query.text'     => $INSERT,
        'db.operation.name' => 'INSERT',
        'sentry.domain'     => ',users,',
      }
    ];

    # Of the spans: name, status and whether it ended
    my $outcome = sub {
      [map { [$_->{name}, $_->{status}, defined $_->{end_timestamp}] }
          children()->@*];
    };

    # A commit failing: a deferred foreign key violated
    my $violate_foreign_key = sub {
      $dbh->do('PRAGMA foreign_keys = ON');
      $dbh->do('CREATE TABLE teams (id INTEGER PRIMARY KEY)');
      $dbh->do('CREATE TABLE posts (team INT REFERENCES teams (id)'
          . ' DEFERRABLE INITIALLY DEFERRED)');
      $dbh->begin_work;
      $dbh->do('INSERT INTO posts VALUES (42)');
      forget_spans();
    };

    it 'records begin_work, commit and rollback as operations' => sub {
      $dbh->begin_work;
      $dbh->do($insert);
      $dbh->commit;
      $dbh->begin_work;
      $dbh->rollback;

      is_matching $recorded->(),
        [
          [
            map { query_crumb($_) } 'BEGIN', $INSERT,
            'COMMIT',                        'BEGIN',
            'ROLLBACK'
          ],
          [
            $operation->('BEGIN'),  $inserted,
            $operation->('COMMIT'), $operation->('BEGIN'),
            $operation->('ROLLBACK'),
          ]
        ];
    };

    # https://develop.sentry.dev/sdk/telemetry/traces/sql-transactions/
    it 'names transaction statements the application runs' => sub {
      $dbh->do('BEGIN');
      $dbh->do('SAVEPOINT before_import');
      $dbh->do('ROLLBACK TO SAVEPOINT before_import');
      $dbh->do('RELEASE before_import');
      $dbh->do('COMMIT;');

      is_deeply $recorded->()->[1], [
        map {
          my ($sql, $name) = $_->@*;
          [
            'db', $sql,
            {
              %sqlite,
              'db.query.text'     => $sql,
              'db.operation.name' => $name
            }
          ]
        } ['BEGIN', 'BEGIN'],
        ['SAVEPOINT before_import',             'SAVEPOINT'],
        ['ROLLBACK TO SAVEPOINT before_import', 'ROLLBACK TO SAVEPOINT'],
        ['RELEASE before_import',               'RELEASE SAVEPOINT'],
        ['COMMIT;',                             'COMMIT'],
      ];
    };

    it 'records turning AutoCommit off and on as BEGIN and COMMIT' => sub {
      my $was = $dbh->{AutoCommit};
      $dbh->{AutoCommit} = 0 if $was;
      $dbh->do($insert);
      $dbh->rollback;
      $dbh->{AutoCommit} = 0;
      $dbh->{AutoCommit} = 1;
      $dbh->{AutoCommit} = 1;
      { local $dbh->{AutoCommit} = 0 }

      is_deeply $recorded->()->[1],
        [
          $operation->('BEGIN'),    $inserted,
          $operation->('ROLLBACK'), $operation->('COMMIT'),
          $operation->('BEGIN'),    $operation->('COMMIT'),
        ];
    };

    it 'records nothing new for connections and commits without one' => sub {
      forget_spans();
      local $SIG{__WARN__} = sub (@) { };
      my $manual = DBI->connect('dbi:SQLite::memory:', '', '',
        { AutoCommit => 0, RaiseError => 1, PrintError => 0 });
      my $automatic = DBI->connect('dbi:SQLite::memory:', '', '',
        { AutoCommit => 1, RaiseError => 1, PrintError => 0 });
      $automatic->commit;
      $automatic->rollback;
      $manual->commit;

      is_deeply [map { $_->{name} } children()->@*],
        ['connect', 'connect', 'COMMIT'];
    };

    it 'marks a failing commit and rethrows' => sub {
      $violate_foreign_key->();
      my $error = eval { $dbh->commit; 1 } ? undef : $@;

      is_deeply [!!($error =~ /FOREIGN KEY constraint failed/), $outcome->()],
        [!!1, [['COMMIT', 'error', 1]]];
    };

    it 'marks a commit returning false without RaiseError' => sub {
      $violate_foreign_key->();
      local $dbh->{RaiseError} = 0;
      my $committed = $dbh->commit;

      is_deeply [!!$committed, $outcome->()], [!!0, [['COMMIT', 'error', 1]]];
    };

    it 'is inactive when the client does not use it' => sub {
      init_client(default_integrations => 0);
      $dbh->begin_work;
      $dbh->commit;
      $dbh->{AutoCommit} = 0;
      $dbh->{AutoCommit} = 1;

      is_deeply $recorded->(), [[], []];
    };
  };

  describe 'rows' => sub {
    my $returned = sub {
      [map { $_->{attributes}{'db.response.returned_rows'} } children()->@*];
    };

    before each => sub {
      $dbh->do($INSERT, undef, $_, 'secret') for qw(jane john);
      forget_spans();
    };

    it 'are those the select methods returned' => sub {
      my $sql     = 'SELECT name, password FROM users';
      my @results = (
        scalar $dbh->selectall_arrayref($sql),
        scalar $dbh->selectall_hashref($sql, 'name'),
        scalar $dbh->selectall_hashref($sql, ['name', 'password']),
        scalar $dbh->selectcol_arrayref($sql),
        scalar $dbh->selectcol_arrayref($sql, { Columns => [1, 2] }),
        scalar $dbh->selectrow_arrayref($sql),
        scalar $dbh->selectrow_hashref("$sql WHERE 0"),
        [$dbh->selectrow_array($sql)],
        scalar $dbh->selectrow_array($sql),
      );
      $dbh->selectall_arrayref($sql);
      $dbh->do('DELETE FROM users WHERE 0');

      is_deeply $returned->(), [2, 2, 2, 2, 2, 1, 0, 1, undef, undef, undef];
    };

    # https://conventions.sentry.dev/attributes/db/#db-response-returned-rows
    it 'are integers' => sub {
      my $sql     = 'SELECT name, password FROM users';
      my @results = (
        scalar $dbh->selectcol_arrayref($sql, { Columns => [1, 2] }),
        scalar $dbh->selectall_arrayref($sql),
        scalar $dbh->selectall_hashref($sql, 'name'),
        scalar $dbh->selectrow_arrayref($sql),
        [$dbh->selectrow_array($sql)],
      );

      my $client = Sentry::Scope->get_client;
      $client->send_buffered('span');
      is_deeply [map { $_->{attributes}{'db.response.returned_rows'} }
        grep { !$_->{is_segment} } $client->transport->spans->@*],
        [
          ({ type => 'integer', value => 2 }) x 3,
          ({ type => 'integer', value => 1 }) x 2
        ];
    };

    # Fetched after the span of execute was sent
    it 'are not recorded for statement handles' => sub {
      my $sth = $dbh->prepare('SELECT name FROM users');
      $sth->execute;
      my $names = $sth->fetchall_arrayref;

      is_deeply [$names, $returned->()], [[['jane'], ['john']], [undef]];
    };
  };

  it 'marks statements on locks' => sub {
    my @statements = (
      'SELECT GET_LOCK(?, 10)',
      "select release_lock('x')",
      'SELECT RELEASE_ALL_LOCKS()',
      'SELECT IS_FREE_LOCK(?), IS_USED_LOCK(?)',
      'SELECT pg_advisory_xact_lock(1)',
      'SELECT pg_try_advisory_lock_shared(1)',
      'SELECT pg_advisory_unlock_all()',
      ' LOCK TABLES users WRITE',
      'UNLOCK TABLES',
      'LOCK TABLE users IN ACCESS EXCLUSIVE MODE',
      'SELECT name FROM users',
      "SELECT 'GET_LOCK' FROM users",
      'SELECT name FROM blocks',
    );

    # Recorded also when they fail, as most do in SQLite
    for my $sql (@statements) {
      eval { $dbh->do($sql, undef, ('x') x ($sql =~ tr/?//)) };
    }

    is_deeply [map { $_->{attributes}{'sentry.op'} } children()->@*],
      [('db.lock') x 10, ('db') x 3];
  };

  describe 'query source' => sub {
    my $source = sub (%options) {
      init_client(enable_db_query_source => 1, %options);
      my $line = __LINE__ + 1;
      $dbh->selectall_arrayref('SELECT name FROM users');
      my %data = children()->[0]{attributes}->%*;
      return { map { ($_ => $data{$_}) } grep {/^code\./} keys %data }, $line;
    };

    it 'names the code that ran slow queries' => sub {
      my ($data, $line) = $source->(db_query_source_threshold_ms => 0);

      is_deeply $data,
        {
          'code.file.path'     => 't/integration-dbi.t',
          'code.line.number'   => $line,
          'code.function.name' => 'main::__ANON__',
        };
    };

    # https://develop.sentry.dev/sdk/telemetry/traces/#enabledbquerysource
    # names code.function.name, the fully qualified name, which holds what
    # code.namespace held
    it 'names the function with its package, without code.namespace' => sub {
      init_client(
        enable_db_query_source       => 1,
        db_query_source_threshold_ms => 0
      );
      Local::Repository::user_names($dbh);
      my %data = children()->[0]{attributes}->%*;

      is_deeply {
        map { ($_ => $data{$_}) } grep {/^code\./} keys %data
      },
        {
          'code.file.path'     => 't/integration-dbi.t',
          'code.line.number'   => Local::Repository->LINE,
          'code.function.name' => 'Local::Repository::user_names',
        };
    };

    it 'leaves queries faster than the threshold alone' => sub {
      my ($data) = $source->(db_query_source_threshold_ms => 3_600_000);

      is_deeply $data, {};
    };

    it 'can be disabled' => sub {
      my ($data) = $source->(
        db_query_source_threshold_ms => 0,
        enable_db_query_source       => 0
      );

      is_deeply $data, {};
    };
  };

  describe 'connecting' => sub {
    my $spans = sub {
      [
        map { [
          $_->{attributes}{'sentry.op'}, $_->{name},
          attributes_of($_),             $_->{status}
        ] } children()->@*
      ];
    };

    it 'records connections made, not cached ones reused' => sub {
      DBI->connect_cached('dbi:SQLite:dbname=:memory:', 'app', 'secret')
        for 1 .. 2;

      is_deeply $spans->(),
        [[
          'db',
          'connect',
          {
            'db.system.name' => 'sqlite',
            'db.driver.name' => 'DBD::SQLite',
            'db.namespace'   => ':memory:',
            'db.user'        => 'app'
          },
          'ok'
        ]];
    };

    it 'marks failed connections' => sub {
      my $error = eval {
        DBI->connect('dbi:SQLite:dbname=/nonexistent/dir/x.db',
          '', '', { RaiseError => 1, PrintError => 0 });
        1;
      } ? undef : $@;

      is_deeply [defined $error, $spans->()],
        [
          !!1,
          [[
            'db',
            'connect',
            {
              'db.system.name' => 'sqlite',
              'db.driver.name' => 'DBD::SQLite',
              'db.namespace'   => '/nonexistent/dir/x.db'
            },
            'error'
          ]]
        ];
    };
  };

  it 'records the database and server, never credentials' => sub {
    my $data_of = sub ($source) {
      Sentry::Integration::DBI->handle_data({ Name => $source });
    };

    is_deeply [
      {
        $data_of->(
          'dbname=app;host=db.example.com;port=5432;password=secret;user=app')
      },
      { $data_of->('database=app;Server=db.example.com;pwd=secret') },
      { $data_of->('/var/lib/app.db') },
      { $data_of->('dbname=/var/lib/my app.db') },
      { $data_of->('dbname=app host=db.example.com password=secret') },
      { $data_of->('postgresql://app:secret@db.example.com/app') },
      { $data_of->('dbname=postgresql://app:secret@db.example.com/app') },
      { $data_of->('dbname=app;port=x5432') },
      { $data_of->('PASSWORD=secret') },
      { $data_of->('') },
      ],
      [
        {
          'db.namespace'   => 'app',
          'server.address' => 'db.example.com',
          'server.port'    => 5432
        },
        { 'db.namespace' => 'app', 'server.address' => 'db.example.com' },
        { 'db.namespace' => '/var/lib/app.db' },
        { 'db.namespace' => '/var/lib/my app.db' },
        { 'db.namespace' => 'app', 'server.address' => 'db.example.com' },
        {},
        {},
        { 'db.namespace' => 'app' },
        {},
        {},
      ];
  };

  # Linear time: t/linear-work.t
  it 'reads a data source with long runs of spaces' => sub {
    my $spaces = ' ' x 16384;
    is_deeply +{
      Sentry::Integration::DBI->handle_data(
        { Name => "dbname=x${spaces}y host=db${spaces}z" }
      )
      },
      {
        'db.namespace'   => 'x' . (' ' x 16384) . 'y',
        'server.address' => 'db' . (' ' x 16384) . 'z'
      };
  };

  it 'keeps the calling context' => sub {
    $dbh->do($INSERT, undef, 'jane', 'secret');

    is_deeply [
      [$dbh->selectrow_array('SELECT name, password FROM users')],
      scalar $dbh->selectrow_array('SELECT name FROM users')
      ],
      [['jane', 'secret'], 'jane'];
  };

  it 'is inactive when the client does not use it' => sub {
    init_client(default_integrations => 0);
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_deeply $recorded->(), [[], []];
  };

  # Under RaiseError, DBI dies with a string: deadlocks, duplicate keys and
  # lost connections of one statement would be one issue
  describe 'error types' => sub {
    my $file = __FILE__;

    before each => sub {
      $SIG{__DIE__} = undef;
      Sentry::Internal::Process->reset_for_tests;
      $_->new->setup_once
        for qw(Sentry::Integration::DBI Sentry::Integration::DieHandler);
      $dbh->do('CREATE TABLE ids (id INTEGER PRIMARY KEY)');
      $dbh->do('INSERT INTO ids VALUES (1)');
    };

    after each => sub { $SIG{__DIE__} = undef };

    # DBD::SQLite reports no SQLSTATE; let it report one, as e.g. DBD::Pg
    # and DBD::mysql do
    my $with_state = sub ($state) {
      $dbh->{HandleSetErr} = sub { $_[3] = $state; return 0 };
    };

    my $reported = sub ($error) {
      my ($exception)
        = reverse Sentry::Scope->get_client->event_from_exception($error)
        ->{exception}{values}->@*;
      return [$exception->@{qw(type value)}];
    };

    my $duplicate = sub {
      my $line = __LINE__ + 1;
      eval { $dbh->do('INSERT INTO ids VALUES (1)'); 1 } and die 'no error';
      return ($@, $line);
    };

    # The application gets the exception and the handle's error as before
    it 'is the SQLSTATE the driver reports' => sub {
      $with_state->('23000');
      my ($error, $line) = $duplicate->();
      my @handle = ($dbh->err, $dbh->errstr, $dbh->state);
      my @last   = ($DBI::err, $DBI::errstr, $DBI::state);

      is_deeply [$error, \@handle, \@last, $reported->($error)],
        [
            'DBD::SQLite::db do failed: UNIQUE constraint failed: ids.id at'
          . " $file line $line.\n",
          ([19, 'UNIQUE constraint failed: ids.id', '23000']) x 2,
          [
            'DBI::Error[23000]',
            'DBD::SQLite::db do failed: UNIQUE constraint failed: ids.id'
          ]
        ];
    };

    it "is the driver's error code without a specific SQLSTATE" => sub {
      my @types;
      for my $state (undef, '', 'S1000', 'HY000') {
        $with_state->($state) if defined $state;
        push @types, $reported->(($duplicate->())[0])->[0];
      }

      is_deeply \@types, [('DBI::Error[SQLite:19]') x 4];
    };

    # A copy, unlike $@ in a list
    my $error_of = sub ($code) {
      return eval { $code->(); 1 } ? undef : $@;
    };

    # $DBI::errstr is that of the handle used last, as without the SDK
    it 'covers statement handles, prepare and connect' => sub {
      $with_state->('42000');
      my $sth = $dbh->prepare('INSERT INTO ids VALUES (?)');
      my @errors;
      for my $code (
        sub { $sth->execute(1) },
        sub { $dbh->prepare('SELEKT 1') },
        sub { $dbh->selectrow_array('SELEKT 1') },
        sub {
          DBI->connect('dbi:SQLite:dbname=/nonexistent/dir/app.db',
            '', '', { RaiseError => 1, PrintError => 0 });
        },
      ) {
        my $error = $error_of->($code);
        push @errors, [$reported->($error)->[0], $DBI::errstr];
      }

      is_deeply \@errors,
        [
          ['DBI::Error[42000]',     'UNIQUE constraint failed: ids.id'],
          ['DBI::Error[42000]',     'near "SELEKT": syntax error'],
          ['DBI::Error[42000]',     'near "SELEKT": syntax error'],
          ['DBI::Error[SQLite:14]', 'unable to open database file'],
        ];
    };

    it 'is the one of the string Mojolicious wrapped' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      $SIG{__DIE__} = undef;
      install_wrapping_handler();
      $with_state->('40001');
      my ($error) = $duplicate->();

      is_deeply [ref $error, $reported->($error)->[0]],
        ['Mojo::Exception', 'DBI::Error[40001]'];
    };

    # Perl stores what the FETCH of the tied $DBI::lasth returns in it
    it 'keeps no handle of a failed statement alive' => sub {
      my $inner;
      {
        my $failing = DBI->connect('dbi:SQLite::memory:', '', '',
          { RaiseError => 1, PrintError => 0 });
        $inner = tied %$failing;
        weaken $inner;
        $error_of->(sub { $failing->do('SELEKT 1') });
      }

      ok !defined $inner;
    };

    # Noted while perl unwinds: catching and rethrowing would run the
    # application's die handler once more
    it 'leaves failing statements, prepare and connect as without the SDK' =>
      sub {
        my %failing = (
          do => sub ($handle_error) {
            local $dbh->{HandleError} = $handle_error;
            $dbh->do('SELECT * FROM nope');
          },
          execute => sub ($handle_error) {
            local $dbh->{HandleError} = $handle_error;
            $dbh->prepare('SELECT ?')->execute(1, 2);
          },
          prepare => sub ($handle_error) {
            local $dbh->{HandleError} = $handle_error;
            $dbh->prepare('SELEKT 1');
          },
          connect => sub ($handle_error) {
            DBI->connect(
              'dbi:SQLite:dbname=/nonexistent/dir/app.db',
              '', '',
              {
                RaiseError  => 1,
                PrintError  => 0,
                HandleError => $handle_error
              }
            );
          },
        );

        # What the application sees after the failure
        my $seen = sub ($name) {
          my $dies = 0;
          Sentry::Internal::Process->reset_for_tests;
          local $SIG{__DIE__} = sub (@) { $dies++ };
          $_->new->setup_once
          for qw(Sentry::Integration::DBI Sentry::Integration::DieHandler);
          my $error = $error_of->(sub {
            $failing{$name}->(sub (@) { ($!, $?) = (2, 512); return 0 });
          });
          my $last = $DBI::lasth;
          return {
            dies        => $dies,
            error       => $error,
            errsv       => $@,
            errno       => 0+ $!,
            child_error => $?,
            last        => [$DBI::err, $DBI::errstr, $DBI::state],
            handle      => [map { $last->$_ } qw(err errstr state)],
            last_handle => refaddr $last,
          };
        };

        my %with_sdk = map { ($_ => $seen->($_)) } sort keys %failing;
        init_db_client(default_integrations => 0);
        my %without_sdk = map { ($_ => $seen->($_)) } sort keys %failing;

        is_deeply \%with_sdk, \%without_sdk;
      };

    # Objects keep their class, which gets the code if they stand for the
    # error, like those of DBIx::Class
    it 'types objects only if they stand for the error' => sub {
      $with_state->('23000');
      my $insert  = 'INSERT INTO ids VALUES (1)';
      my $raising = sub ($handle_error) {
        return $error_of->(sub {
          local $dbh->{HandleError} = $handle_error;
          $dbh->do($insert);
        });
      };
      my @errors = (
        $error_of->(sub {
          local $dbh->{RaiseError} = 0;
          $dbh->do($insert) or die $dbh->errstr;
        }),
        $raising->(sub (@) { die bless {}, 'My::DBError' }),
        $raising->(
          sub (@) { die bless { message => 'failed' }, 'My::DBError' }
        ),
        $raising->(
          sub ($message, @) {
            die bless { message => $message }, 'My::DBError';
          }
        ),
        $raising->(sub ($message, @) { die { message => $message } }),
      );

      is_deeply [map { $reported->($_)->[0] } @errors],
        ['Error', 'My::DBError', 'My::DBError', 'My::DBError[23000]', 'HASH'];
    };
  };

  # DBI reports errors at the Perl statement running when its C code fails,
  # which would be the SDK's call of the original method
  describe 'messages of DBI' => sub {
    my $file = __FILE__;

    it 'name the fetch of the application, recorded or not' => sub {
      my @errors;
      for my $active ($span, undef) {
        Sentry::Scope->get_current_scope->set_span($active);
        my $sth = $dbh->prepare('SELECT name FROM users');
        $sth->execute;
        my $line  = __LINE__ + 1;
        my $error = eval { $sth->fetchall_hashref('nope'); 1 } ? undef : $@;
        push @errors, $error =~ s/ at \Q$file\E line $line\.\n\z//r;
      }

      is_deeply \@errors,
        [
          (
              "DBD::SQLite::st fetchall_hashref failed: Field 'nope' does not"
            . ' exist (not one of name)'
          ) x 2
        ];
    };

    it 'name the statement of the application, as without the SDK' => sub {
      my ($do_line, $execute_line, $warn_line, @warnings);
      my $sth = $dbh->prepare('SELECT ? + ?');
      my $do
        = eval { $do_line = __LINE__; $dbh->do('SELECT * FROM nope') } // $@;
      my $execute = eval { $execute_line = __LINE__; $sth->execute(1) } // $@;
      {
        local $SIG{__WARN__}     = sub ($warning) { push @warnings, $warning };
        local $dbh->{RaiseError} = 0;
        local $dbh->{PrintError} = 1;
        $warn_line = __LINE__ + 1;
        $dbh->do('SELECT * FROM nope');
      }

      is_deeply [$do, $execute, \@warnings],
        [
            "DBD::SQLite::db do failed: no such table: nope at $file line"
          . " $do_line.\n",
          'DBD::SQLite::st execute failed: called with 1 bind variables when'
          . " 2 are needed at $file line $execute_line.\n",
          [
              "DBD::SQLite::db do failed: no such table: nope at $file line"
            . " $warn_line.\n"
          ],
        ];
    };

    it 'name the prepare of the application' => sub {
      my $line  = __LINE__ + 1;
      my $error = eval { $dbh->prepare('SELEKT 1') } // $@;

      is $error, 'DBD::SQLite::db prepare failed: near "SELEKT": syntax error'
        . " at $file line $line.\n";
    };

    it 'name the failing connect of the application' => sub {
      my $source = 'dbi:SQLite:dbname=/nonexistent/dir/app.db';
      my ($croak_line, $carp_line, @warnings);
      my $error = eval {
        $croak_line = __LINE__ + 1;
        DBI->connect($source, '', '', { RaiseError => 1, PrintError => 0 });
      } // $@;
      {
        local $SIG{__WARN__} = sub ($warning) { push @warnings, $warning };
        $carp_line = __LINE__ + 1;
        DBI->connect($source, '', '', { RaiseError => 0, PrintError => 1 });
      }

      is_deeply [map {s/.* at (\S+ line \d+)\.\n\z/$1/sr} $error, @warnings],
        ["$file line $croak_line", "$file line $carp_line"];
    };

    # Drivers without transactions croak in their STORE written in Perl
    it 'name the transaction the driver refuses' => sub {
      my $sponge = DBI->connect('dbi:Sponge:', '', '',
        { RaiseError => 1, PrintError => 0 });
      my ($store_line, $begin_line, @errors);
      eval {
        $store_line = __LINE__ + 1;
        $sponge->{AutoCommit} = 0;
      } or push @errors, $@;
      eval {
        $begin_line = __LINE__ + 1;
        $sponge->begin_work;
      } or push @errors, $@;

      is_deeply \@errors,
        [
          map {"Can't disable AutoCommit at $file line $_.\n"} $store_line,
          $begin_line
        ];
    };

    it 'leave those of callbacks of the application alone' => sub {
      my $handler_line;
      local $dbh->{HandleError} = sub (@) {
        $handler_line = __LINE__ + 1;
        die 'handled';
      };
      my $error = eval { $dbh->do('SELECT * FROM nope') } // $@;

      is $error, "handled at $file line $handler_line.\n";
    };
  };
};

runtests;

package Local::Repository;

use constant LINE => __LINE__ + 3;

sub user_names ($dbh) {
  return $dbh->selectall_arrayref('SELECT name FROM users');
}
