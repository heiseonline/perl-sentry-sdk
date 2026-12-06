use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime                qw(linear_ok);
use Sentry::Instrumentation::Db::Sql qw(parameterize_sql sql_operation);

describe 'Sentry::Instrumentation::Db::Sql' => sub {
  describe 'parameterize_sql' => sub {
    my $parameterized = sub ($system, @statements) {
      return [map { parameterize_sql($_, $system) } @statements];
    };

    it 'replaces strings, also with escaped quotes' => sub {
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
          'SELECT ?, ?',
          'SELECT ?, ?, ?, ?, ?',
          'SELECT ?, ?',
          'UPDATE users SET password = ?',
        ];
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
      );
      is_deeply $parameterized->('postgresql', @statements), \@statements;
    };

    it 'leaves out comments, which may hold anything' => sub {
      is_deeply $parameterized->(
        'mysql',
        "SELECT 1 -- for jane\nFROM t /* 'secret' */ WHERE a = 2",
        "SELECT a # of jane\nFROM t",
        "SELECT a FROM t /* unterminated 'x'",
        ),
        ['SELECT ? FROM t WHERE a = ?', 'SELECT a FROM t', 'SELECT a FROM t'];
    };

    it 'takes double quotes for strings of MySQL, names elsewhere' => sub {
      my $sql = 'SELECT "name" FROM t WHERE a = "jane"';
      is_deeply [
        parameterize_sql($sql, 'mysql'),
        parameterize_sql($sql, 'mariadb'),
        parameterize_sql($sql, 'postgresql'),
        parameterize_sql($sql, 'sqlite'),
        ],
        [
          'SELECT ? FROM t WHERE a = ?',
          'SELECT ? FROM t WHERE a = ?',
          $sql, $sql,
        ];
    };

    it 'keeps quoted names of other kinds' => sub {
      my $sql = 'SELECT `order`, [group] FROM `t1`';
      is parameterize_sql($sql, 'mysql'), $sql;
    };

    it 'keeps no strings after an unterminated name' => sub {
      is_deeply [
        parameterize_sql(q{SELECT "a, 'secret'}, 'postgresql'),
        parameterize_sql(q{SELECT `a, 'secret'}, 'mysql'),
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
        '',
        ),
        [undef, undef, undef, undef, undef];
    };
  };
};

runtests;
