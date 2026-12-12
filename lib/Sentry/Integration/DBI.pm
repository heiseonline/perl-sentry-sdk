package Sentry::Integration::DBI;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Internal::SpanStatus ();

use List::Util                             qw(sum0);
use Sentry::Internal::Exception            ();
use Sentry::Instrumentation::Db            ();
use Sentry::Instrumentation::Local         qw(local_value);
use Sentry::Instrumentation::Db::Sql       qw(parameterize_sql sql_operation);
use Sentry::Internal::Stacktrace::Registry ();
use Scalar::Util                           qw(blessed);
use Sentry::Internal::Text                 qw(trim);

# Spans and breadcrumbs for SQL statements, following
# https://develop.sentry.dev/sdk/telemetry/traces/span-operations/

my %DB_SYSTEM = (
  MariaDB => 'mariadb',
  mysql   => 'mysql',
  Oracle  => 'oracle',
  Pg      => 'postgresql',
  SQLite  => 'sqlite',
  Sybase  => 'sybase',
);

# Database handle methods that run a statement, and the position of the
# bind values in their arguments. Drivers implement some of them in C
# without calling DBI::st::execute, so they are recorded too.
my %DB_METHODS = (
  do                 => 2,
  selectall_arrayref => 2,
  selectall_hashref  => 3,
  selectcol_arrayref => 2,
  selectrow_array    => 2,
  selectrow_arrayref => 2,
  selectrow_hashref  => 2,
);

# Methods beginning or ending a transaction, and the SQL they stand for
my %TRANSACTION_METHODS
  = (begin_work => 'BEGIN', commit => 'COMMIT', rollback => 'ROLLBACK');

# SQLSTATEs telling nothing about the error: none, success, and the
# general errors of ODBC 2 and 3 (DBI's default, DBD::SQLite's only one,
# MySQL's client errors and many of its server's)
use constant _GENERIC_STATES => { map { ($_ => 1) } '', qw(00000 S1000 HY000) };

# Statements that take or test locks: waiting for one looks like a slow
# query otherwise. Named locks of MySQL and MariaDB, advisory locks of
# PostgreSQL, and table locks.
my $LOCKING = qr/
    \b(?:GET_LOCK|RELEASE_(?:ALL_)?LOCKS?|IS_(?:FREE|USED)_LOCK
      |pg_(?:try_)?advisory_(?:xact_)?lock(?:_shared)?
      |pg_advisory_unlock(?:_shared|_all)?)\s*\(
  | \A\s*(?:UN)?LOCK\s+TABLES?\b
/xi;

# How many rows the select* methods of database handles returned. Not those
# fetched from statement handles: their rows come after the span of execute
# has ended and was sent.
my %SELECTED_ROWS = (
  selectall_arrayref => sub ($dbh, $args, $want, @result) {
    return ref $result[0] eq 'ARRAY' ? scalar $result[0]->@* : 0;
  },
  selectcol_arrayref => sub ($dbh, $args, $want, @result) {
    my $columns = ref $args->[1] eq 'HASH' && $args->[1]{Columns};
    my $values  = ref $result[0] eq 'ARRAY' ? scalar $result[0]->@* : 0;
    return
      ref $columns eq 'ARRAY'
      && $columns->@* ? int($values / $columns->@*) : $values;
  },
  selectall_hashref => sub ($dbh, $args, $want, @result) {
    return _rows_of_hash($result[0], $args->[1]);
  },
  selectrow_arrayref => \&_row_if_defined,
  selectrow_hashref  => \&_row_if_defined,

  # In scalar context, a NULL column is no different from no row
  selectrow_array => sub ($dbh, $args, $want, @result) {
    return $want ? !!@result +0 : undef;
  },
);

# Set while a statement is recorded, so that e.g. selectall_arrayref
# calling execute internally results in one span. Dynamically scoped, so that
# it is reset however the statement ends.
our $In_statement;    ## no critic (Variables::ProhibitPackageVars)

# Set by integrations of modules that run statements through DBI (e.g.
# DBIx::Class) while one of theirs runs, see local_statement_context
our $Context;         ## no critic (Variables::ProhibitPackageVars)

# Set while DBI->connect connects and sets up the handle
our $Connecting;      ## no critic (Variables::ProhibitPackageVars)

sub origin ($self) {'auto.db.dbi'}

sub instrumentation_class ($class) {'Sentry::Instrumentation::Db'}

sub install ($self) {
  $self->_patch_statements;
  $self->_patch_transactions;
  $self->_patch_connect;
  return;
}

# Statements of the database handle's methods and of statement handles
sub _patch_statements ($self) {
  $self->_patch_database_method($_) for sort keys %DB_METHODS;
  $self->_patch_execute;
  $self->_patch_prepare;
  return;
}

sub _patch_database_method ($self, $method) {
  my $first_bind = $DB_METHODS{$method};
  my $rows_of    = $SELECTED_ROWS{$method};
  $self->patch(
    'DBI',
    'DBI::db',
    $method,
    {
      # The arguments go to the driver as given: an attribute left out is
      # not the same as one passed as undef to every driver
      before => sub ($integration, $context, $dbh, @args) {
        return if $In_statement;
        my $statement = $args[0];
        return $integration->_start_statement(
          $integration->instrumentation($context),
          $dbh,
          ref $statement ? $statement->{Statement} : $statement,
          [@args[$first_bind .. $#args]],
          $rows_of && { of => $rows_of, arguments => \@args },
        );
      },
      after   => \&_statement_done,
      finally => \&_end_span,
    }
  );
  return;
}

sub _patch_execute ($self) {
  $self->patch(
    'DBI',
    'DBI::st',
    'execute',
    {
      before => sub ($integration, $context, $sth, @bind) {
        return if $In_statement;
        return $integration->_start_statement(
          $integration->instrumentation($context),
          $sth->{Database}, $sth->{Statement}, \@bind);
      },
      after   => \&_statement_done,
      finally => \&_end_span,
    }
  );
  return;
}

# Statements failing to compile, which some drivers (e.g. DBD::SQLite)
# find at prepare already. Those of do and select* are theirs.
sub _patch_prepare ($self) {
  $self->patch(
    'DBI',
    'DBI::db',
    'prepare',
    {
      before => sub ($integration, $context, $dbh, @) {
        return $In_statement ? () : $dbh;
      },
      after => \&_noting_error,
    }
  );
  return;
}

sub _patch_transactions ($self) {
  $self->_patch_transaction_method($_) for sort keys %TRANSACTION_METHODS;
  $self->_patch_autocommit;
  return;
}

sub _patch_transaction_method ($self, $method) {
  $self->patch(
    'DBI',
    'DBI::db',
    $method,
    {
      # Ineffective (DBI warns): there is no transaction to end
      before => sub ($integration, $context, $dbh, @) {
        return if $method ne 'begin_work' && _attribute($dbh, 'AutoCommit');
        return $integration->start_operation($context, $dbh,
          $TRANSACTION_METHODS{$method});
      },
      after   => \&operation_done,
      finally => \&_end_span,
    }
  );
  return;
}

# Turning AutoCommit off begins a transaction like begin_work, turning it
# on again commits it (see DBI's AutoCommit). Every attribute of every
# handle is stored through here: other keys, and what connect sets up, go
# to the original without a frame of the SDK.
sub _patch_autocommit ($self) {
  $self->patch(
    'DBI',
    'DBI::common',
    'STORE',
    {
      before => sub ($integration, $context, $handle, $key, $value) {
        my $was = _fetch($handle, 'AutoCommit');
        return if !defined $was || !$was == !$value;
        return $integration->start_operation($context, $handle,
          $value ? 'COMMIT' : 'BEGIN');
      },
      after   => \&operation_done,
      finally => \&end_operation,
    },
    records => sub ($handle, $key, @) {
      $key eq q{AutoCommit} && !$Connecting && !$In_statement;
    }
  );
  return;
}

sub _patch_connect ($self) {
  $self->_patch_dbi_connect;
  $self->_patch_driver_connect;
  return;
}

# Sets up the attributes passed: a handle starting with AutoCommit off is
# no transaction begun yet, and drivers may report it off until set. A
# failing connect raises the error of the driver handle, the last one
# used.
sub _patch_dbi_connect ($self) {
  $self->patch(
    'DBI', 'DBI',
    'connect',
    {
      before => sub ($integration, $context, @) {
        return local_value(\$Connecting, 1);
      },
      after => sub ($integration, $context, $connecting, $outcome) {
        _note_error(_last_handle(), $outcome->error)
          if defined $outcome->error;
      },
    }
  );
  return;
}

# Called by DBI->connect, connect_cached (on a cache miss) and
# Apache::DBI for connections actually made, not for reused ones. A span
# "connect", with the data source of the statements' spans and the user,
# but never the password.
sub _patch_driver_connect ($self) {
  $self->patch(
    'DBI',
    'DBI::dr',
    'connect',
    {
      before => sub ($integration, $context, $drh, $source, $user = undef, @)
      {
        my $db = $integration->instrumentation($context);
        return {
          db   => $db,
          span => $db->start_span({
            op          => 'db',
            description => 'connect',
            data        => $db->span_data(
              _driver_fields(_attribute($drh, 'Name')),
              _connection_fields($source),
              user => $user,
            ),
          }),
        };
      },
      after => sub ($integration, $context, $state, $outcome) {
        $state->{span}->set_status(Sentry::Internal::SpanStatus::ERROR)
          if $state->{span} && $outcome->has_returned && !$outcome->value;
      },
      finally => \&_end_span,
    }
  );
  return;
}

sub _end_span ($integration, $context, $state, $outcome) {
  $state->{db}->end_span($state->{span}, $outcome);
  return;
}

sub _row_if_defined ($handle, $args, $want, @result) {
  return defined $result[0] ? 1 : 0;
}

# fetchall_hashref nests a level of hashes per key field
sub _rows_of_hash ($hash, $key_fields) {
  return 0 if ref $hash ne 'HASH';
  my $depth = ref $key_fields eq 'ARRAY' ? scalar $key_fields->@* : 1;
  my @level = ($hash);
  @level = map { values $_->%* } grep { ref eq 'HASH' } @level
    for 1 .. $depth - 1;
  return sum0 map { ref eq 'HASH' ? scalar keys $_->%* : 0 } @level;
}

# The state of a statement being recorded: its span and what its
# breadcrumb tells. $rows: { of => counting the rows of the result,
# arguments }.
sub _start_statement ($self, $db, $dbh, $sql, $bind, $rows = undef) {

  # What the SDK reads of the handles below is no statement either
  my $nested = local_value(\$In_statement, 1);

  # Bind values may be credentials or personal data and, unlike request
  # parameters, have no names a scrubber could judge them by
  my %params
    = $db->context->options->record_sql_params
    ? $db->query_parameters($bind)->%*
    : ();

  # The system for the breadcrumb's query, the rest for a recorded span
  my %driver = _driver_fields(_attribute($dbh, 'Driver', 'Name'));
  my ($parameterized, $text, $text_parameterized, %text);
  if (defined $sql) {
    $parameterized = parameterize_sql($sql, $driver{system});
    ($text, $text_parameterized) = $db->query_text($parameterized, $sql);
    %text = ('db.query.text' => $text);
  }

  my $span = $db->start_span(sub {
    my $operation
      = defined $parameterized ? sql_operation($parameterized) : undef;
    _span_context(
      $db,
      defined $sql && $sql =~ $LOCKING ? 'db.lock' : 'db',
      {
        $db->span_data(
          %driver,
          _connection_fields(_attribute($dbh, 'Name')),
          operation => $operation
        )->%*,
        %params,
        $text_parameterized ? () : %text
      },
      $parameterized,
      $text_parameterized ? \%text : {},
    );
  });
  return {
    db                 => $db,
    dbh                => $dbh,
    span               => $span,
    text               => $text,
    params             => %params ? \%params : undef,
    text_parameterized => $text_parameterized,
    rows               => $rows,
    nested             => $nested,
  };
}

sub _statement_done ($self, $context, $state, $outcome) {
  my ($db, $dbh, $span, $rows) = $state->@{qw(db dbh span rows)};
  _note_error($dbh, $outcome->error) if defined $outcome->error;
  $db->add_query_source($span);

  # Called in void context, the result is unknown
  if ($span && $rows && $outcome->has_returned && defined $outcome->want) {
    my $returned = $rows->{of}
      ->($dbh, $rows->{arguments}, $outcome->want, $outcome->result);
    $span->set_attribute('db.response.returned_rows' => $returned)
      if defined $returned;
  }
  $self->_add_breadcrumb($db, $state->{text}, $state->{params},
    $state->{text_parameterized});
  return;
}

# What DBI and drivers do through methods rather than SQL of the
# application, named after the SQL it stands for. Statements and attributes
# DBI runs and stores meanwhile (e.g. begin_work turning AutoCommit off) are
# part of it. Spec: telemetry/traces/sql-transactions/
# For the phases of other integrations too (see DBIx::Class's savepoints):
# the state of the operation, or nothing inside a statement; the phases
# after and finally of the operation are operation_done and end_operation.
sub start_operation ($self, $context, $dbh, $operation, $description = undef) {
  return if $In_statement;
  my $nested = local_value(\$In_statement, 1);

  $description //= $operation;
  my $db = $self->instrumentation($context);
  return {
    db          => $db,
    dbh         => $dbh,
    description => $description,
    nested      => $nested,
    span        => $db->start_span(sub {
      _span_context($db, 'db',
        $db->span_data(_handle_fields($dbh), operation => $operation),
        $description, {});
    }),
  };
}

sub operation_done ($self, $context, $state, $outcome) {
  my ($db, $span) = $state->@{qw(db span)};
  _note_error($state->{dbh}, $outcome->error) if defined $outcome->error;

  # Without RaiseError, a failure returns false (unseen in void context)
  $span->set_status(Sentry::Internal::SpanStatus::ERROR)
    if $span
    && $outcome->has_returned
    && defined $outcome->want
    && !$outcome->value;
  $db->add_query_source($span);
  $self->_add_breadcrumb($db, $state->{description});
  return;
}

sub end_operation ($self, $context, $state, $outcome) {
  return _end_span($self, $context, $state, $outcome);
}

# The error of the handle of a call that died
sub _noting_error ($self, $context, $handle, $outcome) {
  _note_error($handle, $outcome->error) if defined $outcome->error;
  return;
}

# Under RaiseError, DBI dies with a string naming the handle's error: the
# same type for every error, so deadlocks, duplicate keys and lost
# connections of a statement would be one issue. The handle knows which
# error it was. The event gets the type DBI::Error[<SQLSTATE>], or
# DBI::Error[<driver>:<error code>] if the driver reports no specific
# SQLSTATE. An object a HandleError callback throws for the error (e.g.
# DBIx::Class::Exception) keeps its class: <class>[<code>]. The exception
# the application gets stays as it was.
sub _note_error ($handle, $error) {
  my $exception = Sentry::Internal::Exception->new(thrown => $error);
  my $raised    = $exception->reported;
  return if !$handle || (ref $raised && !blessed $raised);

  # Each method call makes its handle the one $DBI::err and friends read:
  # the last one is called again with a method keeping its error
  my $last = _last_handle();
  local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
  my ($err, $errstr, $state, $driver) = eval {
    ($handle->err, $handle->errstr, $handle->state, _driver_name($handle));
  };
  guarded(sub { $last->FETCH('Type') }) if $last;

  # Warnings and information (err 0 or "") are no errors; a message that
  # does not name the error is none of DBI's, e.g. an exception of the
  # application or one of DBIx::Class's own
  return
       if !$err
    || !defined $errstr
    || !length $errstr
    || index(ref $raised ? $exception->message : $raised, $errstr) < 0;

  my $code = _error_code($err, $state, $driver) // return;
  Sentry::Internal::Stacktrace::Registry->record_type($raised,
    (ref $raised || 'DBI::Error') . "[$code]");
  return;
}

# The inner handle of $DBI::lasth. Reading the variable would keep the
# handle alive until it is read again: perl stores what the FETCH of a tied
# variable returns in the variable.
sub _last_handle () {
  my $tie = tied $DBI::lasth or return undef;    ## no critic (Variables::ProhibitPackageVars)
  return DBI::var::FETCH($tie);
}

sub _error_code ($err, $state, $driver) {
  return $state
    if defined $state
    && $state =~ /\A[0-9A-Z]{5}\z/
    && !_GENERIC_STATES->{$state};
  return "$driver:$err" if defined $driver && $err =~ /\A-?[0-9]+\z/;
  return undef;
}

# Of database, statement and driver handles; FETCH also reads inner handles
# such as $DBI::lasth
sub _driver_name ($handle) {
  my $type = $handle->FETCH('Type') // '';
  my $driver
    = $type eq 'dr' ? $handle
    : $type eq 'db' ? $handle->FETCH('Driver')
    : $type eq 'st' ? $handle->FETCH('Database')->FETCH('Driver')
    :                 return undef;
  return $driver->FETCH('Name');
}

# For integrations of modules that run statements through DBI (e.g.
# DBIx::Class): { origin, data } of the spans of the statements run until
# the returned object goes, see Sentry::Instrumentation::Local
sub local_statement_context ($class, $context) {
  return local_value(\$Context, $context);
}

# Named after the parameterized statement, see Sentry::Instrumentation::Db.
# $as_is: attributes holding it, which are not scrubbed.
sub _span_context ($db, $op, $data, $parameterized, $as_is) {
  my $context = $Context // {};
  my %data    = ($data->%*, ($context->{data} // {})->%*);
  return {
    op            => $op,
    description   => $db->span_name({ %data, $as_is->%* }, $parameterized),
    data          => \%data,
    parameterized => $as_is,
    defined $context->{origin} ? (origin => $context->{origin}) : (),
  };
}

sub _add_breadcrumb ($self, $db, $message, $data = undef, $parameterized = !!0)
{
  return unless $self->breadcrumbs;
  $db->add_breadcrumb({
    type     => 'query',
    category => 'query',
    message  => $message,
    $data          ? (data          => $data)                   : (),
    $parameterized ? (parameterized => { message => $message }) : (),
  });
  return;
}

# The database and server of $dbh, for spans of other integrations as well
sub handle_data ($class, $dbh) {
  return Sentry::Instrumentation::Db->span_data(_handle_fields($dbh))->%*;
}

sub _handle_fields ($dbh) {
  return (
    _driver_fields(_attribute($dbh, 'Driver', 'Name')),
    _connection_fields(_attribute($dbh, 'Name')),
  );
}

# The database and the module talking to it
sub _driver_fields ($driver) {
  $driver //= '';
  return (
    system => $DB_SYSTEM{$driver} // lc $driver,
    length $driver ? (driver => "DBD::$driver") : (),
  );
}

# The data source after "dbi:<driver>:" is either just the database (a file
# for SQLite) or key=value pairs, separated by ";" or (DBD::Pg) by whitespace before a key,
# which may include a password. A value that looks like a URL or another
# pair may carry credentials as well and is left out. The separator matches
# only from the start of a run of spaces, which keeps it linear.
sub _connection_fields ($source) {
  return ()                             if !defined $source;
  return (namespace => _plain($source)) if $source !~ /=/;

  my %pairs;
  for my $pair (split /;|(?<!\s)\s++(?=\w+\s*=)/, $source) {
    my ($key, $value) = map { trim($_) } split /=/, $pair, 2;
    $pairs{ lc $key } = $value if defined $value && length $key;
  }
  return (
    namespace => _plain(_first(\%pairs, qw(dbname database db))),
    address   => _plain(_first(\%pairs, qw(host hostname server))),
    port      => _first(\%pairs, qw(port)),
  );
}

# Undef for a value that may carry credentials
sub _plain ($value) {
  return defined $value && $value !~ m{=|@|://} ? $value : undef;
}

sub _first ($pairs, @keys) {
  my ($key) = grep { defined $pairs->{$_} && length $pairs->{$_} } @keys;
  return defined $key ? $pairs->{$key} : undef;
}

# Handles of foreign drivers may die on attribute access. The application
# may inspect $@ of an earlier eval after the statement.
sub _attribute ($dbh, @path) {
  local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
  return eval {
    my $value = $dbh;
    $value = $value->{$_} for @path;
    $value;
  };
}

# Like _attribute, for the handle STORE gets: DBI's inner one, whose hash
# lacks the attributes kept by DBI and drivers
sub _fetch ($handle, $key) {
  local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
  return eval { $handle->FETCH($key) };
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::DBI - Spans and breadcrumbs for DBI statements

=head1 DESCRIPTION

Enabled by default. Records statements run via C<do>, the C<select*>
methods and C<execute> as spans (op C<db>) and breadcrumbs (category
C<query>). Connections made (by C<connect>, C<connect_cached> when it
connects, or L<Apache::DBI>) get a span C<connect> (op C<db>) with the
attributes of the data source and the user name passed (C<db.user>, never the
password).

=head2 Parameterized statements

The span is named after the statement with each literal replaced by C<?>,
as L<https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/#query-parameterization>
asks: strings (also with escaped quotes, C<E''>, C<N''>, C<X''> and
dollar quoting of PostgreSQL), numbers and each value of an C<IN> list.
Placeholders (C<?>, C<?1>, C<$1>, C<:1>, C<:name>) stay, comments are
left out and whitespace is collapsed:

  $dbh->do(q{UPDATE users SET plan = 'pro' WHERE id IN (17, 23) -- admin});
  # span "UPDATE users SET plan = ? WHERE id IN (?, ?)"

MySQL and MariaDB take double quotes for strings, other databases for
names, as the SQL standard. SQLite takes a double-quoted word for a string
where an expression may stand and no name matches: there it is hidden,
where only a name may stand (qualified, after C<FROM>, as the columns of
C<INSERT> and C<SET>) it stays, as do the names DBIx::Class quotes with
C<quote_names> in queries. Brackets quote names in SQL Server, Sybase and
SQLite. Whether a backslash escapes a quote depends on the database and
its settings: a string with a backslash before a quote hides the rest of
the statement, whichever reading is right. The name never holds the values, as server-side scrubbing does not
read span names. C<db.query.text> and the breadcrumb are the same text,
with L<Sentry::SDK/"send_default_pii"> the statement as it is. The values
bound to placeholders are recorded only with
L<Sentry::SDK/"record_sql_params">. Spans carry the C<db.operation.name> of
the statement: the verb (C<SELECT>, C<INSERT>, C<UPDATE>, C<DELETE>,
C<REPLACE>, C<MERGE>, C<CALL>, C<CREATE>, C<ALTER>, C<DROP>, C<TRUNCATE>),
or that of a transaction statement (see L</Transactions>).

Spans of the C<select*> methods carry the number of rows returned
(C<db.response.returned_rows>), unless called in void context. Rows fetched
from a statement handle after C<execute> are not recorded: the span of
C<execute> has ended and was sent by then. Drivers reading rows only when
they are fetched (e.g. L<DBD::SQLite>, L<DBD::mysql> with
C<mysql_use_result>) spend that time outside of the span.

Statements taking, releasing or testing locks get the op C<db.lock>
instead, so that waiting for a lock stands out from slow queries: named
locks of MySQL and MariaDB (C<GET_LOCK>, C<RELEASE_LOCK>,
C<RELEASE_ALL_LOCKS>, C<IS_FREE_LOCK>, C<IS_USED_LOCK>), advisory locks of
PostgreSQL (C<pg_advisory_lock> and its variants) and C<LOCK TABLES> /
C<UNLOCK TABLES> (C<LOCK TABLE> of PostgreSQL). They still count as queries
in Sentry's Queries insight. Spans carry the attributes C<db.system.name>
(e.g. C<mysql>), C<db.driver.name> (e.g. C<DBD::mysql>), C<db.query.text>,
C<db.operation.name> and, as far as the data source names them,
C<db.namespace> (the database), C<server.address> and C<server.port>;
never its credentials.

  use Sentry::Integration::DBI;

  Sentry::SDK->init({
    integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
  });

=head2 Transactions

Where a database transaction begins and ends, how long its commit or rollback took
(e.g. syncing to disk, waiting for locks) and whether it was rolled back:
C<begin_work>, C<commit> and C<rollback> are spans C<BEGIN>, C<COMMIT>
and C<ROLLBACK> (op C<db>, with C<db.operation.name> and the attributes of
the connection) and breadcrumbs, as
L<https://develop.sentry.dev/sdk/telemetry/traces/sql-transactions/>
asks. So is turning C<AutoCommit> off (C<BEGIN>) and on again, which
commits (C<COMMIT>):

  my $was = $dbh->{AutoCommit};
  $dbh->{AutoCommit} = 0;    # span BEGIN
  $dbh->do('CALL import_orders()');
  $dbh->rollback;            # span ROLLBACK
  $dbh->{AutoCommit} = $was; # span COMMIT (of the transaction begun anew)

A commit or rollback failing gets the status C<error>, also
when it returns false without C<RaiseError> (unless called in void
context); a rollback itself is no error. C<commit> and C<rollback> with
C<AutoCommit> on (ineffective) and the attributes passed to C<connect>
are not recorded. No statement is added; storing other attributes costs
some 0.2 microseconds more.

Transaction statements the application runs as SQL are statements like
any other, with the C<db.operation.name> the same spec names: C<BEGIN>
(also for C<BEGIN TRANSACTION>, C<BEGIN DEFERRED> and the like),
C<START TRANSACTION>, C<COMMIT> (also for C<END>), C<ROLLBACK> (also for
C<ABORT>), C<SAVEPOINT>, C<RELEASE SAVEPOINT> and
C<ROLLBACK TO SAVEPOINT>, without the name of the savepoint:

  $dbh->do('SAVEPOINT before_import');    # db.operation.name SAVEPOINT

=head2 Error types

With C<RaiseError>, DBI dies with a string, which Sentry would report with
the type C<Error> for every error of a statement: a deadlock, a duplicate
key and a lost connection at the same C<< $dbh->do >> would be one issue.
When DBI raises the error of a handle in C<do>, the C<select*> methods,
C<prepare>, C<execute>, C<connect> (also C<connect_cached>) or the
transaction methods, the exception is reported with a type naming the
error:

=over

=item C<DBI::Error[40001]>

The SQLSTATE of the error (C<< $h->state >>), unless it is a general one
(C<S1000>, C<HY000>) or none.

=item C<DBI::Error[mysql:2006]>

Otherwise the driver and its error code (C<< $h->err >>):
L<DBD::SQLite> reports no SQLSTATE (always C<S1000>), so its errors are
told apart by SQLite's result code (e.g. C<SQLite:19> for constraints,
C<SQLite:5> for a busy database); L<DBD::mysql> and L<DBD::MariaDB> report
C<HY000> for client errors (e.g. C<mysql:2006>, server gone away) and some
server errors (e.g. C<mysql:1205>, lock wait timeout). L<DBD::Pg> reports
the SQLSTATE of the server (e.g. C<23505> for a duplicate key, C<40P01> for
a deadlock).

=back

The exception the application catches, C<< $h->err >>, C<< $h->errstr >>
and C<< $h->state >> stay as they are; only the event's type changes. The
value is DBI's message. An object a C<HandleError> callback throws keeps
its class, followed by the code if its message contains the error message:
L<DBIx::Class> throws a duplicate key as a L<DBIx::Class::Exception>,
reported as C<DBIx::Class::Exception[23505]> with L<DBD::Pg> or
C<DBIx::Class::Exception[SQLite:19]> with L<DBD::SQLite>, while its own
exceptions (e.g. a relationship that does not exist) stay
C<DBIx::Class::Exception>. A string a C<HandleError> callback dies with
gets the type if it contains the error message. Messages of the
application, e.g. C<< $dbh->do($sql) or die $dbh->errstr >>, keep the type
C<Error>. L<Sentry::SDK/"ignore_errors"> takes the full type, e.g.
C<DBI::Error[40001]>.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 instrumentation_class

See L<Sentry::Integration::Base/"instrumentation_class">.

=head2 start_operation, operation_done, end_operation

  before => sub ($integration, $context, $storage, $name) {
    my $dbi = $context->integration('Sentry::Integration::DBI') or return;
    my $operation = $dbi->start_operation($context, $storage->dbh,
      'SAVEPOINT', "SAVEPOINT $name") or return;
    return { dbi => $dbi, operation => $operation };
  },
  after => sub ($integration, $context, $call, $outcome) {
    $call->{dbi}->operation_done($context, $call->{operation}, $outcome);
  },
  finally => sub ($integration, $context, $call, $outcome) {
    $call->{dbi}->end_operation($context, $call->{operation}, $outcome);
  },

For integrations of modules on top of DBI (see
L<Sentry::Integration::DBIxClass>), in the phases of
L<Sentry::Integration::Base/"patch"> of a method that does on C<$dbh> what
the SQL C<$operation> would (e.g. a method of the driver instead of SQL):
records it as a span (op C<db>, the name defaulting to C<$operation>,
which is its C<db.operation.name>) and breadcrumb. C<start_operation>
returns the state of the call, nothing inside a statement or operation
being recorded: statements and operations the method runs are part of it,
not recorded on their own. C<$context> is the context of the call: its
client records it.

=head2 local_statement_context

  before => sub ($integration, $context, $storage, $source, @) {
    return Sentry::Integration::DBI->local_statement_context(
      { origin => $integration->origin, data => { 'db.collection.name' => $source } });
  },

For integrations of modules running statements through DBI: the spans of
the statements run until the returned object goes (see
L<Sentry::Instrumentation::Local>) get the C<origin> and C<data> given.

=head2 handle_data

  my %data = Sentry::Integration::DBI->handle_data($dbh);

The attributes the spans of C<$dbh> carry: C<db.system.name>,
C<db.driver.name> and, as far as the data source names them,
C<db.namespace>, C<server.address> and C<server.port>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.dbi> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
