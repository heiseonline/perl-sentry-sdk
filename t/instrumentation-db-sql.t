use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime qw(linear_ok);
use Sentry::Instrumentation::Db::Sql
  qw(parameterize_sql sql_operation sql_tables);

describe 'Sentry::Instrumentation::Db::Sql' => sub {
  describe 'parameterize_sql' => sub {
    my $parameterized = sub ($system, @statements) {
      return [map { parameterize_sql($_, $system) } @statements];
    };

    it 'replaces strings, also with quotes in them' => sub {
      is_deeply $parameterized->(
        'postgresql',
        q{SELECT * FROM users WHERE name = 'jane' AND motto = 'it''s'},
        q{SELECT 'it\'s secret', 'x'},
        q{SELECT E'a\nb', N'name', X'ff', B'01', U&'d\0061t'},
        q{SELECT $$secret$$, $body$it's $$ here$body$},
        q{UPDATE users SET password = 'oops},
        ),
        [
          'SELECT * FROM users WHERE name = ? AND motto = ?',
          'SELECT ?',    'SELECT ?, ?, ?, ?, ?',
          'SELECT ?, ?', 'UPDATE users SET password = ?',
        ];
    };

    # Whether a backslash escapes depends on the database and its settings
    it 'hides the rest after a quote a backslash may escape' => sub {
      is_deeply [
        map { parameterize_sql(q{WHERE a = 'C:\temp\' AND b = 'secret'}, $_) }
          qw(postgresql sqlite mysql)
        ],
        ['WHERE a = ?', 'WHERE a = ?', 'WHERE a = ?'];
    };

    it 'replaces strings after names and introducers' => sub {
      is_deeply $parameterized->(
        'mysql',
        q{SELECT _utf8mb4'secret', DATE'2020-01-01', interval'1 day'},
        ),
        ['SELECT _utf8mb4?, DATE?, interval?'];
    };

    it 'replaces numbers of other bases and with separators' => sub {
      is parameterize_sql('SELECT 0b1010, 0o17, 1_000_000, 0x_ff',
        'postgresql'), 'SELECT ?, ?, ?, ?';
    };

    it 'replaces numbers, not digits of names' => sub {
      is_deeply $parameterized->(
        'postgresql',
        'SELECT col1, t2.c3 FROM t2 WHERE a = 17 AND b > 1.5e3',
        'SELECT * FROM t WHERE x = .5 OR y = -3 OR z = 0xFF LIMIT 10 OFFSET 20',
        ),
        [
          'SELECT col1, t2.c3 FROM t2 WHERE a = ? AND b > ?',
          'SELECT * FROM t WHERE x = ? OR y = -? OR z = ? LIMIT ? OFFSET ?',
        ];
    };

    it 'replaces each value of IN lists' => sub {
      is_deeply $parameterized->(
        'mysql',
        'SELECT * FROM users WHERE id IN (1, 2, 3)',
        q{SELECT * FROM users WHERE name IN ('jane','joe')},
        ),
        [
          'SELECT * FROM users WHERE id IN (?, ?, ?)',
          'SELECT * FROM users WHERE name IN (?,?)',
        ];
    };

    it 'keeps placeholders' => sub {
      my @statements = (
        'INSERT INTO users VALUES (?, ?)',
        'SELECT * FROM users WHERE id = $1 AND name = $2',
        'SELECT * FROM users WHERE id = :id OR id = :c0',
        'SELECT * FROM users WHERE id = %s',
        'SELECT * FROM users WHERE id = :1 OR id = ?2',
      );
      is_deeply $parameterized->('postgresql', @statements), \@statements;
    };

    it 'leaves out comments, which may hold anything' => sub {
      is_deeply $parameterized->(
        'mysql',
        "SELECT 1 -- for jane\nFROM t /* 'secret' */ WHERE a = 2",
        "SELECT a # of jane\nFROM t",
        "SELECT a FROM t /* unterminated 'x'",
        '/* a /* nested */ secret */ SELECT a FROM t',
        ),
        [
          'SELECT ? FROM t WHERE a = ?',
          'SELECT a FROM t',
          'SELECT a FROM t',
          'SELECT a FROM t'
        ];
    };

    # MySQL and MariaDB unless ANSI_QUOTES
    it 'takes double quotes for strings of MySQL, names elsewhere' => sub {
      my $sql = 'SELECT "name" FROM "t" WHERE a = "jane"';
      is_deeply {
        map { ($_ => parameterize_sql($sql, $_)) }
          qw(mysql mariadb postgresql oracle)
      },
        {
          mysql      => 'SELECT ? FROM ? WHERE a = ?',
          mariadb    => 'SELECT ? FROM ? WHERE a = ?',
          postgresql => $sql,
          oracle     => $sql,
        };
    };

    # SQLite takes a double-quoted word for a string where an expression
    # may stand and no name matches
    it 'keeps double-quoted names of SQLite only where no string may stand' =>
      sub {
        my @statements = (
          'SELECT "name", "me"."id" FROM "users" "me" WHERE a = "jane"',
          'UPDATE "main"."users" SET "name" = ?, "plan" = "pro" WHERE ( "id" = ? )',
          'INSERT INTO "users" ( "name", "plan") VALUES ( ?, "pro" )',
          'SELECT * FROM t WHERE b IN ("x", "y") AND c = "it""s"',
          'SELECT * FROM "users WHERE password = ?',
        );
        is_deeply {
          map { ($_ => parameterize_sql($_, 'sqlite')) } @statements
        },
        {
          $statements[0] => 'SELECT ?, "me"."id" FROM "users" "me" WHERE a = ?',
          $statements[1] =>
          'UPDATE "main"."users" SET "name" = ?, "plan" = ? WHERE ( ? = ? )',
          $statements[2] =>
          'INSERT INTO "users" ( "name", "plan") VALUES ( ?, ? )',
          $statements[3] => 'SELECT * FROM t WHERE b IN (?, ?) AND c = ?',
          $statements[4] => 'SELECT * FROM ?',
        };
      };

    it 'keeps bracketed names of SQL Server, Sybase and SQLite' => sub {
      my $sql = q{SELECT [it's], [a]]b] FROM [Sales 2024] WHERE x = 'y'};
      is_deeply {
        map { ($_ => parameterize_sql($sql, $_)) }
          qw(microsoft.sql_server sybase sqlite)
      },
        {
          map { ($_ => q{SELECT [it's], [a]]b] FROM [Sales 2024] WHERE x = ?}) }
          qw(microsoft.sql_server sybase sqlite)
        };
    };

    # As DBIx::Class writes them with quote_names, by the quotes of each
    # driver
    it 'keeps the quoted names of DBIx::Class with quote_names' => sub {
      my %quoted = (
        sqlite                 => ['"', '"'],
        postgresql             => ['"', '"'],
        oracle                 => ['"', '"'],
        mysql                  => ['`', '`'],
        mariadb                => ['`', '`'],
        'microsoft.sql_server' => ['[', ']'],
      );
      my $statement = sub ($system, $literal) {
        my ($open, $close) = $quoted{$system}->@*;
        my $q = sub ($name) {
          join '.', map {"$open$_$close"} split /\./, $name;
        };
        return
            'SELECT '
          . $q->('me.id') . ', '
          . $q->('me.name')
          . ' FROM '
          . $q->('users') . ' '
          . $q->('me')
          . ' LEFT JOIN '
          . $q->('posts') . ' '
          . $q->('posts') . ' ON '
          . $q->('posts.user_id') . ' = '
          . $q->('me.id')
          . ' WHERE ( '
          . $q->('me.name')
          . " = ? AND "
          . $q->('me.age')
          . " > $literal )";
      };
      is_deeply {
        map {
          my $sql = $statement->($_, 30);
          ($_ => [parameterize_sql($sql, $_), sql_tables($sql, $_)])
        } keys %quoted
      },
        { map { ($_ => [$statement->($_, '?'), [qw(posts users)]]) }
          keys %quoted };
    };

    it 'keeps quoted names of other kinds' => sub {
      my $sql = 'SELECT `order`, [group] FROM `t1`';
      is parameterize_sql($sql, 'mysql'), $sql;
    };

    it 'keeps no strings after an unterminated name' => sub {
      is_deeply [
        parameterize_sql(q{SELECT "a, 'secret'}, 'postgresql'),
        parameterize_sql(q{SELECT `a, 'secret'}, 'postgresql'),
        ],
        [q{SELECT "a, ?}, q{SELECT `a, ?}];
    };

    it 'collapses whitespace' => sub {
      is parameterize_sql("  SELECT\n  a,\tb\n FROM t ;\n", 'sqlite'),
        'SELECT a, b FROM t ;';
    };

    it 'takes linear time' => sub {
      linear_ok(
        sub ($size) {
          my $sql
            = 'SELECT '
            . join(', ', map {qq{'a\\'$_', 1.5, "x" /* c */}} 1 .. $size)
            . q{ 'unterminated \\};

          # Statements parsed once are not parsed again
          my $run = 0;
          return sub { parameterize_sql($sql . $run++, 'mysql') };
        },
        2_000
      );
    };

    it 'takes linear time for SQLite' => sub {
      linear_ok(
        sub ($size) {
          my $sql
            = 'UPDATE "t" SET '
            . join(', ', map {qq{"c$_" = "v$_", "t"."d" = 'x'}} 1 .. $size)
            . ' WHERE "id" = "unterminated';
          my $run = 0;
          return sub { parameterize_sql($sql . $run++, 'sqlite') };
        },
        500
      );
    };
  };

  describe 'sql_operation' => sub {
    my $operations = sub (@statements) {
      return [map { sql_operation($_) } @statements];
    };

    # https://develop.sentry.dev/sdk/telemetry/traces/sql-transactions/
    it 'names transaction statements without their arguments' => sub {
      is_deeply $operations->(
        'begin',
        'BEGIN TRANSACTION;',
        'BEGIN DEFERRED',
        'BEGIN ISOLATION LEVEL SERIALIZABLE, READ ONLY',
        'START TRANSACTION READ ONLY',
        'commit work',
        'END TRANSACTION',
        'COMMIT AND NO CHAIN',
        'ROLLBACK',
        'ABORT',
        'SAVEPOINT sp1',
        'savepoint "my point"',
        'RELEASE SAVEPOINT sp1',
        'RELEASE sp1',
        'ROLLBACK TO SAVEPOINT sp1',
        'rollback work to sp1',
        ),
        [
          'BEGIN',                 'BEGIN',
          'BEGIN',                 'BEGIN',
          'START TRANSACTION',     'COMMIT',
          'COMMIT',                'COMMIT',
          'ROLLBACK',              'ROLLBACK',
          'SAVEPOINT',             'SAVEPOINT',
          'RELEASE SAVEPOINT',     'RELEASE SAVEPOINT',
          'ROLLBACK TO SAVEPOINT', 'ROLLBACK TO SAVEPOINT',
        ];
    };

    it 'names statements by their verb' => sub {
      is_deeply $operations->(
        '  select * from t',
        'INSERT INTO t VALUES (?)',
        'UPDATE t SET a = ?',
        'DELETE FROM t',
        'CALL import_orders()',
        'CREATE TABLE t (a INT)',
        ),
        [qw(SELECT INSERT UPDATE DELETE CALL CREATE)];
    };

    # Blocks of Oracle and several statements begin with BEGIN as well
    it 'knows no operation of other statements' => sub {
      is_deeply $operations->(
        'WITH x AS (SELECT 1) SELECT * FROM x',
        'BEGIN import_orders; END;',
        'BEGIN; INSERT INTO t VALUES (1); COMMIT',
        'PRAGMA foreign_keys = ON',
        '(SELECT 1) UNION (SELECT 2)',
        '',
        ),
        [undef, undef, undef, undef, undef, undef];
    };
  };
  describe 'sql_tables' => sub {
    # The tables of each statement, by statement
    my $tables = sub ($system, @statements) {
      return { map { ($_ => sql_tables($_, $system)) } @statements };
    };

    it 'finds the tables of reads and writes, sorted, once each' => sub {
      is_deeply $tables->(
        'postgresql',
        'SELECT o.id, c.name FROM orders o JOIN customers AS c ON c.id = o.customer_id',
        'SELECT * FROM orders WHERE id IN (SELECT order_id FROM order_lines)',
        'INSERT INTO orders (id) SELECT id FROM drafts',
        'UPDATE orders SET total = ? WHERE id = ?',
        'DELETE FROM orders USING customers c, carts WHERE ?',
        'SELECT * FROM a, b AS y, c z WHERE a.id = b.id',
        'SELECT * FROM orders o LEFT JOIN orders p ON p.id = o.parent_id',
        'DROP TABLE IF EXISTS imports, exports',
        ),
        {
          'SELECT o.id, c.name FROM orders o JOIN customers AS c ON c.id = o.customer_id'
          => [qw(customers orders)],
          'SELECT * FROM orders WHERE id IN (SELECT order_id FROM order_lines)'
          => [qw(order_lines orders)],
          'INSERT INTO orders (id) SELECT id FROM drafts' =>
          [qw(drafts orders)],
          'UPDATE orders SET total = ? WHERE id = ?'            => ['orders'],
          'DELETE FROM orders USING customers c, carts WHERE ?' =>
          [qw(carts customers orders)],
          'SELECT * FROM a, b AS y, c z WHERE a.id = b.id' => [qw(a b c)],
          'SELECT * FROM orders o LEFT JOIN orders p ON p.id = o.parent_id' =>
          ['orders'],
          'DROP TABLE IF EXISTS imports, exports' => [qw(exports imports)],
        };
    };

    it 'finds the tables of subqueries and joins in parentheses' => sub {
      is_deeply $tables->(
        'postgresql',
        'SELECT * FROM a, (SELECT * FROM b) x, c',
        'SELECT * FROM ((a JOIN b ON a.id = b.id)) JOIN c ON ?',
        'SELECT * FROM a LEFT JOIN (b JOIN c ON b.id = c.id) ON ?',
        'SELECT * FROM a, LATERAL (SELECT * FROM b) x',
        'SELECT * FROM a JOIN b USING (id)',
        ),
        {
          'SELECT * FROM a, (SELECT * FROM b) x, c' => [qw(a b c)],
          'SELECT * FROM ((a JOIN b ON a.id = b.id)) JOIN c ON ?' =>
          [qw(a b c)],
          'SELECT * FROM a LEFT JOIN (b JOIN c ON b.id = c.id) ON ?' =>
          [qw(a b c)],
          'SELECT * FROM a, LATERAL (SELECT * FROM b) x' => [qw(a b)],
          'SELECT * FROM a JOIN b USING (id)'            => [qw(a b)],
        };
    };

    # As Relay names them: the last part, lower case
    it 'takes the name of qualified and quoted tables, in lower case' => sub {
      is_deeply $tables->(
        'postgresql',
        'SELECT * FROM shop.Orders',
        'SELECT * FROM "Shop"."Order Lines"',
        'SELECT * FROM "say ""hi"""',
        'UPDATE ONLY prices SET a = ?',
        'CREATE TABLE IF NOT EXISTS imports (a INT, b INT)',
        'SELECT a.from FROM t1 a',
        ),
        {
          'SELECT * FROM shop.Orders'          => ['orders'],
          'SELECT * FROM "Shop"."Order Lines"' => ['order lines'],
          'SELECT * FROM "say ""hi"""'         => ['say "hi"'],
          'UPDATE ONLY prices SET a = ?'       => ['prices'],
          'CREATE TABLE IF NOT EXISTS imports (a INT, b INT)' => ['imports'],
          'SELECT a.from FROM t1 a'                           => ['t1'],
        };
    };

    # Double quotes are strings in MySQL, names elsewhere
    it 'reads the quotes of the database' => sub {
      is_deeply [
        sql_tables('SELECT "me"."id" FROM "users" "me"',             'sqlite'),
        sql_tables('UPDATE LOW_PRIORITY `shop`.`stock` SET a = "x"', 'mysql'),
        sql_tables(
          'SELECT * FROM [dbo].[Orders] [o]', 'microsoft.sql_server'
        ),
        sql_tables(
          'SELECT * FROM [Sales 2024] JOIN [a]]b] ON ?',
          'microsoft.sql_server'
        ),
        sql_tables('SELECT * FROM [unterminated', 'microsoft.sql_server'),
        ],
        [
          ['users'],  ['stock'],
          ['orders'], ['a]b', 'sales 2024'],
          ['unterminated']
        ];
    };

    it
      'takes no FROM of functions and comparisons, no variable for a table' =>
      sub {
        is_deeply $tables->(
          'postgresql',
          'SELECT EXTRACT(YEAR FROM created_at) FROM orders',
          'SELECT TRIM(BOTH ? FROM name), SUBSTRING(sku FROM ?) FROM stock',
          'SELECT * FROM orders WHERE a IS DISTINCT FROM b',
          'INSERT INTO t VALUES (?) ON DUPLICATE KEY UPDATE a = ?',
          'SELECT * FROM t FOR NO KEY UPDATE',
          'SELECT x INTO @v FROM t',
        ),
        {
          'SELECT EXTRACT(YEAR FROM created_at) FROM orders' => ['orders'],
          'SELECT TRIM(BOTH ? FROM name), SUBSTRING(sku FROM ?) FROM stock' =>
          ['stock'],
          'SELECT * FROM orders WHERE a IS DISTINCT FROM b' => ['orders'],
          'INSERT INTO t VALUES (?) ON DUPLICATE KEY UPDATE a = ?' => ['t'],
          'SELECT * FROM t FOR NO KEY UPDATE'                      => ['t'],
          'SELECT x INTO @v FROM t'                                => ['t'],
        };
      };

    it 'finds none in statements without tables' => sub {
      is_deeply $tables->(
        'postgresql', 'SELECT 1', 'BEGIN', 'SELECT * FROM (SELECT 1) x', ''
        ),
        {
          'SELECT 1'                   => [],
          'BEGIN'                      => [],
          'SELECT * FROM (SELECT 1) x' => [],
          ''                           => []
        };
    };

    it 'reads the start of long statements only' => sub {
      my $values = join ', ', ('(?)') x 2000;
      is_deeply sql_tables(
        "INSERT INTO t VALUES $values; SELECT * FROM late"), ['t'];
    };

    it 'takes linear time' => sub {
      linear_ok(
        sub ($size) {
          my $sql
            = 'SELECT * FROM '
            . join(', ', map {"t$_ x$_"} 1 .. $size)
            . ' WHERE '
            . join(' AND ', map {"a$_ IN (SELECT b FROM u$_)"} 1 .. $size);
          return sub { sql_tables($sql) };
        },
        20
      );
    };
  };
};

runtests;
