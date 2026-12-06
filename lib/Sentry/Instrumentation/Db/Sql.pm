package Sentry::Instrumentation::Db::Sql;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(parameterize_sql sql_operation sql_tables);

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

# The tables a statement reads or writes, as Relay derives them for the
# Queries insight (sql_tables_from_query in relay-event-normalization's
# span/tag_extraction.rs): the last part of each name, in lower case,
# sorted, once each. Read from the tokens of the statement in one pass, not
# parsed: names after FROM (and its comma list), JOIN, INTO, UPDATE, TABLE
# and USING, also in parentheses of joins and subqueries, not in those of
# functions (EXTRACT(YEAR FROM ...)). Only the start of long statements
# (bulk inserts) is read: tables come first.
use constant _MAX_TABLES_LENGTH => 4096;

my $TABLE_TOKEN = qr{
  ("(?:[^"]++|"")*+"|`(?:[^`]++|``)*+`|[\w\$]++|[^\s\w"`\$])
}x;

# Double quotes after FROM, JOIN, ... quote names in SQLite as well
my %TABLE_DIALECT = (mysql => 'mysql', mariadb => 'mysql');

my %TABLE_BEFORE
  = map { ($_ => 1) } qw(FROM JOIN STRAIGHT_JOIN INTO UPDATE TABLE USING);

# Followed by a comma list of tables
my %TABLE_LIST = map { ($_ => 1) } qw(FROM TABLE USING);

# FROM and UPDATE that name no table
my %NOT_TABLE_AFTER
  = (FROM => { DISTINCT => 1 }, UPDATE => { map { ($_ => 1) } qw(KEY FOR DO) });

my %TABLE_MODIFIERS = map { ($_ => 1) }
  qw(ONLY IF NOT EXISTS LATERAL LOW_PRIORITY HIGH_PRIORITY DELAYED IGNORE QUICK);

# Parentheses holding a query
my %SUBQUERY = (SELECT => !!1, WITH => !!1);

# Words that are no table or alias
my %NOT_NAME = map { ($_ => 1) } qw(
  WHERE JOIN STRAIGHT_JOIN INNER LEFT RIGHT FULL CROSS NATURAL OUTER ON USING
  GROUP ORDER LIMIT HAVING UNION EXCEPT INTERSECT WINDOW FOR SET VALUES
  RETURNING OFFSET FETCH LOCK WITH SELECT DEFAULT
);

sub sql_tables ($sql, $system = undef) {
  my $dialect = $TOKENS{ $TABLE_DIALECT{ $system // '' } // 'standard' };
  my @tokens  = _parameterize(substr($sql, 0, _MAX_TABLES_LENGTH), $dialect)
    =~ /$TABLE_TOKEN/g;

  # levels: of each level of parentheses, whether it holds the arguments of
  # a function and whether a comma there is followed by a table; expected:
  # a table is next; alias: its alias may be next
  my %state = (levels => [{}], tables => {}, previous => '');
  while (defined(my $token = shift @tokens)) {
    if ($token eq '(' || $token eq ')') {
      _parenthesis(\%state, $token, $tokens[0]);
    } elsif (!$state{levels}[-1]{function}) {
      _table_token(\%state, $token, \@tokens);
    }
    $state{previous} = uc $token;
  }
  return [sort keys $state{tables}->%*];
}

sub _parenthesis ($state, $token, $next) {
  my $levels = $state->{levels};
  if ($token eq '(') {
    my $tables = $state->{expected} && $state->{previous} ne 'USING';
    push $levels->@*, { function => !$tables && !$SUBQUERY{ uc($next // '') } };
    $state->@{qw(expected alias)} = ($tables, !!0);
    return;
  }
  my $closed = $levels->@* > 1 ? pop $levels->@* : $levels->[-1];
  $state->@{qw(expected alias)} = (!!0, !$closed->{function});
  return;
}

# A token outside the parentheses of functions; takes the rest of a
# qualified table name from $tokens
sub _table_token ($state, $token, $tokens) {
  my $keyword = $state->{previous} eq '.' ? '' : uc $token;
  return if $state->{expected} && $TABLE_MODIFIERS{$keyword};
  if ($state->{expected} && _is_name($token)) {
    my $table = _unquoted($token);
    while (($tokens->[0] // '') eq '.' && ($tokens->[1] // '') =~ /\A["`\w\$]/)
    {
      shift $tokens->@*;
      $table = _unquoted(shift $tokens->@*);
    }
    $state->{tables}{ lc $table } = !!1;
    $state->@{qw(expected alias)} = (!!0, !!1);
    return;
  }
  return if $state->{alias} && $keyword eq 'AS';

  my $level = $state->{levels}[-1];
  my ($expected, $alias) = (!!0, !!0);
  if ($token eq ',') {
    $expected = $level->{list};
  } elsif ($TABLE_BEFORE{$keyword}
    && !$NOT_TABLE_AFTER{$keyword}{ $state->{previous} }) {
    $expected = !!1;
    $level->{list} = $TABLE_LIST{$keyword};
  } elsif (!($state->{alias} && _is_name($token)) && $token =~ /\A\w/) {
    $level->{list} = !!0;
  }
  $state->@{qw(expected alias)} = ($expected, $alias);
  return;
}

sub _is_name ($token) {
  return $token =~ /\A["`]/
    || ($token =~ /\A[\w\$]/ && !$NOT_NAME{ uc $token });
}

sub _unquoted ($name) {
  my ($quote, $quoted) = $name =~ /\A(["`])(.*)\1\z/s or return $name;
  return $quoted =~ s/$quote$quote/$quote/gr;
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

=head2 sql_tables

  my $tables = sql_tables('SELECT * FROM orders o JOIN customers c ON ...');
  # ['customers', 'orders']

The tables a statement reads or writes, sorted, each once: the last part
of their names, in lower case, as Relay derives them for the Queries
insight. Found in the tokens of the statement, without parsing it. The
second argument is the C<db.system.name>, as for L</parameterize_sql>.

=cut
