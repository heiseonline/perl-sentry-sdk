use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use DBI;
use Local::CpuTime qw(cpu_seconds);
use Sentry::Client;
use Sentry::Options;
use Sentry::Scope;
use Sentry::Integration::DBI;
use Sentry::Tracing::Span;

Sentry::Integration::DBI->new->setup_once(sub { });

my $INSERT = 'INSERT INTO users VALUES (?, ?)';

describe 'Sentry::Integration::DBI' => sub {
  my $dbh;
  my $span;

  before each => sub {
    $dbh = DBI->connect('dbi:SQLite::memory:', '', '',
      { RaiseError => 1, PrintError => 0 });
    $dbh->do('CREATE TABLE users (name TEXT, password TEXT)');

    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new);
    $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
  };

  my $recorded = sub {
    return [
      [
        map { $_->{message} }
          Sentry::Scope->get_isolation_scope->breadcrumbs->@*
      ],
      [map { [$_->op, $_->description, $_->data] } $span->spans->@*],
    ];
  };

  it 'marks its spans as made by the integration' => sub {
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_deeply [map { $_->origin } $span->spans->@*], ['auto.db.dbi'];
  };

  it 'records statements without bind values by default' => sub {
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_deeply $recorded->(),
      [
        [$INSERT],
        [[
          'db', $INSERT,
          {
            'db.system.name' => 'sqlite',
            'db.driver.name' => 'DBD::SQLite',
            'db.namespace'   => ':memory:',
            'db.query.text'  => $INSERT,
          }
        ]]
      ];
  };

  it 'records bind values with record_sql_params' => sub {
    local Sentry::Scope->get_client->_options->{record_sql_params} = 1;
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_deeply [
      Sentry::Scope->get_isolation_scope->breadcrumbs->[0]{data},
      $span->spans->[0]->data
      ],
      [
        { 'db.params' => ['jane', 'secret'] },
        {
          'db.system.name' => 'sqlite',
          'db.driver.name' => 'DBD::SQLite',
          'db.namespace'   => ':memory:',
          'db.query.text'  => $INSERT,
          'db.params'      => ['jane', 'secret']
        },
      ];
  };

  it 'records one span for statements that run execute internally' => sub {
    $dbh->do($INSERT, undef, 'jane', 'secret');
    $dbh->selectall_arrayref('SELECT * FROM users');

    is_deeply [map { $_->description } $span->spans->@*],
      [$INSERT, 'SELECT * FROM users'];
  };

  it 'takes the statement of a statement handle' => sub {
    my $sth = $dbh->prepare('SELECT name FROM users');
    $dbh->selectall_arrayref($sth);

    is_deeply [map { $_->description } $span->spans->@*],
      ['SELECT name FROM users'];
  };

  it 'marks failing statements and rethrows' => sub {
    my $error = do {
      local $@;
      eval { $dbh->do('SELECT * FROM nope') };
      $@;
    };

    is_deeply [
      !!($error =~ /no such table/),
      map { [$_->status, defined $_->timestamp] } $span->spans->@*
      ],
      [!!1, ['internal_error', 1]];
  };

  it 'leaves $@ of an earlier eval alone' => sub {
    my $errsv = do {
      local $@;
      eval { die "earlier\n" };
      $dbh->do($INSERT, undef, 'jane', 'secret');
      $dbh->prepare('SELECT 1')->execute;
      $@;
    };

    is_deeply [$errsv, scalar $span->spans->@*], ["earlier\n", 2];
  };

  describe 'fetching' => sub {
    my $returned = sub {
      [map { $_->data->{'db.response.returned_rows'} } $span->spans->@*];
    };

    before each => sub {
      $dbh->do($INSERT, undef, $_, 'secret') for qw(jane john);
      $span->spans([]);
    };

    it 'records the rows fetched and the time it took' => sub {
      my $sth = $dbh->prepare('SELECT name FROM users');
      $sth->execute;
      my @names;
      while (my $row = $sth->fetchrow_arrayref) { push @names, $row->[0] }
      my $data = $span->spans->[0]->data;

      is_deeply [
        \@names,
        $data->{'db.response.returned_rows'},
        $data->{'db.fetch.duration_ms'} > 0
        ],
        [['jane', 'john'], 2, !!1];
    };

    it 'counts each fetch method once' => sub {
      my %fetch = (
        fetch          => sub ($sth) { $sth->fetch while $sth->{Active} },
        fetchrow_array =>
          sub ($sth) { 1 while my @row = $sth->fetchrow_array },
        fetchrow_hashref      => sub ($sth) { 1 while $sth->fetchrow_hashref },
        fetchall_arrayref     => sub ($sth) { $sth->fetchall_arrayref },
        fetchall_hashref      => sub ($sth) { $sth->fetchall_hashref('name') },
        scalar_fetchrow_array =>
          sub ($sth) { 1 while defined scalar $sth->fetchrow_array },
        batches => sub ($sth) {
          1 while ($sth->fetchall_arrayref(undef, 1) // [])->@*;
        },
      );
      for my $name (sort keys %fetch) {
        my $sth = $dbh->prepare('SELECT name, password FROM users');
        $sth->execute;
        $fetch{$name}->($sth);
      }

      is_deeply $returned->(), [(2) x keys %fetch];
    };

    it 'counts rows of NULL columns' => sub {
      $dbh->do('INSERT INTO users VALUES (NULL, NULL)');
      $span->spans([]);
      my $sth = $dbh->prepare('SELECT name FROM users');
      $sth->execute;
      while ($sth->{Active}) { my $name = $sth->fetchrow_array }

      is_deeply $returned->(), [3];
    };

    it 'starts counting again with each execution' => sub {
      my $sth = $dbh->prepare('SELECT name FROM users WHERE name = ?');
      for my $name (qw(jane nobody)) {
        $sth->execute($name);
        $sth->fetchall_arrayref;
      }

      is_deeply $returned->(), [1, 0];
    };

    it 'leaves the span of an earlier execution alone' => sub {
      my $sth = $dbh->prepare('SELECT name FROM users');
      $sth->execute;
      $sth->fetch;
      my $rows = $dbh->selectall_arrayref($sth);

      is_deeply $returned->(), [1, 2];
    };

    it 'records the rows of the select methods' => sub {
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

    is_deeply [map { $_->op } $span->spans->@*],
      [('db.lock') x 10, ('db') x 3];
  };

  describe 'query source' => sub {
    my $source = sub (%options) {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(_options => Sentry::Options->new(\%options)));
      my $line = __LINE__ + 1;
      $dbh->selectall_arrayref('SELECT name FROM users');
      my %data = $span->spans->[0]->data->%*;
      return { map { ($_ => $data{$_}) } grep {/^code\./} keys %data }, $line;
    };

    it 'names the code that ran slow queries' => sub {
      my ($data, $line) = $source->(db_query_source_threshold_ms => 0);

      is_deeply $data,
        {
          'code.filepath' => 't/integration-dbi.t',
          'code.lineno'   => $line,
          'code.function' => 'main::__ANON__',
        };
    };

    it 'leaves fast queries alone' => sub {
      my ($data) = $source->();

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
      [map { [$_->op, $_->description, $_->data, $_->status] }
          $span->spans->@*];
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
          undef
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
            'internal_error'
          ]]
        ];
    };
  };

  it 'records the database and server, never credentials' => sub {
    my $data_of = \&Sentry::Integration::DBI::_connection_data;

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

  it 'reads the data source in linear time' => sub {
    my %data;
    cmp_ok cpu_seconds(sub {
      %data = Sentry::Integration::DBI::_connection_data(
        'dbname=x' . (' ' x 16384) . 'y host=db' . (' ' x 16384) . 'z');
      }),
      '<', 0.1;
    is_deeply \%data,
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
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { default_integrations => 0 }));
    $dbh->prepare($INSERT)->execute('jane', 'secret');

    is_deeply $recorded->(), [[], []];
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
