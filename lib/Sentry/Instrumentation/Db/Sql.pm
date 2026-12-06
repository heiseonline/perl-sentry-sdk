package Sentry::Instrumentation::Db::Sql;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(parameterize_sql sql_operation);

# https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/#query-parameterization:
# literals become "?". The tokens are matched possessively, each from a
# fixed start: linear time for any statement. Unterminated strings and
# comments run to the end, so that nothing of them shows.

# Comments of PostgreSQL nest
my $COMMENT = qr{
  --[^\n]*+
  | (?<comment>/\*(?:[^/*]++|/(?!\*)|\*(?!/)|(?&comment))*+(?:\*/|\z))
}x;

# Whether a backslash escapes the quote after it depends on the database
# and its settings (MySQL, standard_conforming_strings of PostgreSQL): a
# string with one hides the rest of the statement, which is right for
# either reading. Introducers (_utf8mb4'', DATE'') belong to the string.
my $SINGLE_QUOTED = qr{
  (?:(?<![\w\$])(?:[NnEeBbXx]|[Uu]&))?
  '(?:[^'\\]++|''|\\(?!'))*+(?:'|\\'.*+|\z)
}xs;
my $DOUBLE_QUOTED = qr{"(?:[^"\\]++|""|\\(?!"))*+(?:"|\\".*+|\z)}s;
my $DOLLAR_QUOTED
  = qr{(?<![\w\$])\$((?:[A-Za-z_]\w*+)?)\$(?:[^\$]++|\$(?!\g{-1}\$))*+(?:\$\g{-1}\$|\z)}s;

# Not the digits of names or of placeholders ($1, :1, ?1)
my $NUMBER = qr{
  (?<![\w\$.:?])
  (?:0[xX][[:xdigit:]_]++
    | 0[bB][01_]++
    | 0[oO][0-7_]++
    | [0-9][0-9_]*+(?:\.[0-9_]*+)?(?:[eE][+-]?[0-9]++)?
    | \.[0-9]++(?:[eE][+-]?[0-9]++)?)
  (?![\w\$])
}x;

# Unterminated, the rest is tokenized as usual
my $BACKQUOTED  = qr{`(?:[^`]++|``)*+`};
my $QUOTED_NAME = qr{"(?:[^"]++|"")*+"|$BACKQUOTED};

# MySQL and MariaDB take double quotes for strings (unless ANSI_QUOTES)
# and # for comments as well. SQLite takes a double-quoted word for a
# string if no column has its name.
my %DIALECT = (mysql => 'mysql', mariadb => 'mysql', sqlite => 'sqlite');

my %TOKENS = (
  standard => qr{
    (?<dropped>$COMMENT) | (?<literal>$SINGLE_QUOTED|$DOLLAR_QUOTED|$NUMBER)
    | (?<kept>$QUOTED_NAME)
  }x,
  sqlite => qr{
    (?<dropped>$COMMENT) | (?<literal>$SINGLE_QUOTED|$DOUBLE_QUOTED|$NUMBER)
    | (?<kept>$BACKQUOTED)
  }x,
  mysql => qr{
    (?<dropped>$COMMENT|\#[^\n]*+)
    | (?<literal>$SINGLE_QUOTED|$DOUBLE_QUOTED|$NUMBER)
    | (?<kept>$BACKQUOTED)
  }x,
);

# The statements an application runs are few: those parameterized last are
# kept, rather than parsed for each run. Long ones (bulk inserts with their
# values) are not: they are seldom run again and would hold memory.
use constant { _MAX_CACHED => 1000, _MAX_CACHED_LENGTH => 2048 };
my %Parameterized;

sub parameterize_sql ($sql, $system = undef) {
  my $tokens = $TOKENS{ $DIALECT{ $system // '' } // 'standard' };
  return _parameterize($sql, $tokens) if length $sql > _MAX_CACHED_LENGTH;

  my $key = ($system // '') . "\0$sql";
  return $Parameterized{$key} //= do {
    %Parameterized = () if keys %Parameterized >= _MAX_CACHED;
    _parameterize($sql, $tokens);
  };
}

sub _parameterize ($sql, $tokens) {
  my $parameterized = $sql =~ s{$tokens|\s++}{
    defined $+{literal} ? '?' : $+{kept} // ' '
  }gre;
  $parameterized =~ tr/ //s;
  return $parameterized =~ s/\A | \z//gr;
}

# https://develop.sentry.dev/sdk/telemetry/traces/sql-transactions/: the
# statement without its arguments; synonyms (END, ABORT, BEGIN WORK) by
# the name of the statement they stand for
my %TRANSACTION = (
  BEGIN    => 'BEGIN',
  COMMIT   => 'COMMIT',
  END      => 'COMMIT',
  ROLLBACK => 'ROLLBACK',
  ABORT    => 'ROLLBACK',
);

# Verbs naming what a statement does; others (e.g. WITH) do not
my %VERBS = map { ($_ => 1) } qw(
  SELECT INSERT UPDATE DELETE REPLACE MERGE CALL CREATE ALTER DROP TRUNCATE
);

# Of a single statement as parameterize_sql returns it: blocks of Oracle
# (BEGIN ...; END;) and several statements have none
sub sql_operation ($sql) {
  my $statement = uc($sql =~ s/\A\s++|[\s;]++\z//gr);
  return undef if $statement eq '' || index($statement, ';') >= 0;

  return 'ROLLBACK TO SAVEPOINT'
    if $statement
    =~ /\A(?:ROLLBACK|ABORT)(?:\s++(?:WORK|TRANSACTION))?\s++TO\b/;
  return 'RELEASE SAVEPOINT' if $statement =~ /\ARELEASE\b/;
  return 'SAVEPOINT'         if $statement =~ /\ASAVEPOINT\b/;
  return 'START TRANSACTION' if $statement =~ /\ASTART\s++TRANSACTION\b/;
  if ($statement =~ /\A(BEGIN|COMMIT|END|ROLLBACK|ABORT)\b(.*)\z/s) {
    my ($verb, $modes) = ($1, $2);
    return $modes =~ /\A[\w\s,]*+\z/ ? $TRANSACTION{$verb} : undef;
  }
  my ($verb) = $statement =~ /\A(\w++)/ or return undef;
  return $VERBS{$verb} ? $verb : undef;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Db::Sql - Parameterized SQL and its operation

=head1 DESCRIPTION

Helpers of L<Sentry::Integration::DBI>, for
integrations of other libraries alike.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 FUNCTIONS

=head2 parameterize_sql

  my $parameterized = parameterize_sql($sql, 'postgresql');

The statement with each literal (string, number) replaced by C<?>,
comments left out and whitespace collapsed, as
L<https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/#query-parameterization>
asks for. Placeholders stay. The second argument is the
C<db.system.name>: MySQL, MariaDB and SQLite take double quotes for
strings, other databases for names.

=head2 sql_operation

  my $operation = sql_operation('ROLLBACK TO SAVEPOINT sp1');

The C<db.operation.name> of a statement: the statement of transactions
without its arguments (C<BEGIN>, C<COMMIT>, C<ROLLBACK>, C<SAVEPOINT>,
C<RELEASE SAVEPOINT>, C<ROLLBACK TO SAVEPOINT>, C<START TRANSACTION>), see
L<https://develop.sentry.dev/sdk/telemetry/traces/sql-transactions/>, or
the verb of others (e.g. C<SELECT>). Undefined for several statements and
those of other kinds.

=cut
