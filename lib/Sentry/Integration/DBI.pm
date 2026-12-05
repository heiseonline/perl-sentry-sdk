package Sentry::Integration::DBI;
use Sentry::Base 'Sentry::Integration::Base';

use List::Util                   qw(sum0);
use Sentry::Clock                ();
use Sentry::Exception            ();
use Sentry::Guard                ();
use Sentry::Integration::Patcher ();
use Sentry::Scope                ();
use Sentry::Stacktrace::Registry ();
use Scalar::Util                 qw(blessed weaken);
use Sentry::Util                 qw(trim);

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

use constant _MS_PER_SECOND => 1000;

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

# How many rows a call of a fetch method of statement handles returned
my %FETCHED_ROWS = (
  fetch             => \&_row_if_defined,
  fetchrow_arrayref => \&_row_if_defined,
  fetchrow_hashref  => \&_row_if_defined,
  fetchrow_array    => \&_rows_of_fetchrow_array,
  fetchall_arrayref => sub ($sth, $args, $want, @result) {
    return ref $result[0] eq 'ARRAY' ? scalar $result[0]->@* : 0;
  },
  fetchall_hashref => sub ($sth, $args, $want, @result) {
    return _rows_of_hash($result[0], $args->[0]);
  },
);

# How many rows the select* methods of database handles returned
my %SELECTED_ROWS = (
  selectall_arrayref => $FETCHED_ROWS{fetchall_arrayref},
  selectcol_arrayref => sub ($dbh, $args, $want, @result) {
    my $columns = ref $args->[1] eq 'HASH' && $args->[1]{Columns};
    my $values  = ref $result[0] eq 'ARRAY' ? scalar $result[0]->@* : 0;
    return
      ref $columns eq 'ARRAY'
      && $columns->@* ? $values / $columns->@* : $values;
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
# DBIx::Class) while one of theirs runs: the origin of its span and further
# data
our $Context;         ## no critic (Variables::ProhibitPackageVars)

# Set during a fetch, so that fetch methods calling others count once
our $In_fetch;        ## no critic (Variables::ProhibitPackageVars)

# Set while DBI->connect connects and sets up the handle
our $Connecting;      ## no critic (Variables::ProhibitPackageVars)

# Where a statement handle keeps the span of its execution and what has
# been fetched since; DBI reserves private_* attributes for such uses
use constant _FETCH_STATE => 'private_sentry_fetch';

sub origin ($self) {'auto.db.dbi'}

sub install ($self) {
  for my $method (sort keys %DB_METHODS) {
    my $first_bind = $DB_METHODS{$method};
    $self->patch(
      'DBI', 'DBI::db', $method,

      # The arguments go to the driver as given: an attribute left out is
      # not the same as one passed as undef to every driver
      sub ($integration, $orig, $dbh, @args) {
        return $orig->($dbh, @args) if $In_statement;

        my $statement = $args[0];
        my $sql       = ref $statement ? $statement->{Statement} : $statement;
        my $rows_of   = $SELECTED_ROWS{$method};
        return $integration->_record(
          $dbh, $sql,
          [@args[$first_bind .. $#args]],
          sub { $orig->($dbh, @args) },
          $rows_of && sub ($span, $want, @result) {

            # Called in void context, the result is unknown
            return if !defined $want;
            my $rows = $rows_of->($dbh, \@args, $want, @result);
            $span->data->{'db.response.returned_rows'} = $rows
              if defined $rows;
          }
        );
      }
    );
  }

  $self->patch(
    'DBI',
    'DBI::st',
    'execute',
    sub ($integration, $orig, $sth, @bind) {
      # Also run by selectall_* and the like, which record the fetches
      # themselves: rows of an earlier execution are no longer counted
      _set_fetch_state($sth, undef);
      return $orig->($sth, @bind) if $In_statement;

      return $integration->_record(
        $sth->{Database},
        $sth->{Statement},
        \@bind,
        sub { $orig->($sth, @bind) },
        sub ($span, @) {
          my %state = (span => $span, rows => 0, seconds => 0);

          # The transaction holds the span; a cached statement handle
          # must not keep it after the transaction has been sent
          weaken $state{span};
          _set_fetch_state($sth, \%state);
        }
      );
    }
  );

  # The rows a statement returned and the time it took to fetch them, which
  # its span does not cover: drivers like DBD::SQLite or DBD::mysql with
  # mysql_use_result read rows from the database only when fetched. Called
  # per row, so they skip `patch` and its lookup of the client: whether to
  # record was decided at the execution. Fetches of statements without span
  # run the original alone.
  Sentry::Integration::Patcher::when_loaded(
    DBI => sub {
      return if $self->is_disabled;
      for my $method (sort keys %FETCHED_ROWS) {
        Sentry::Integration::Patcher::around('DBI::st', $method,
          _fetch_wrapper($FETCHED_ROWS{$method}),
          ref $self, records => \&_fetch_state);
      }
    }
  );

  for my $method (sort keys %TRANSACTION_METHODS) {
    $self->patch(
      'DBI',
      'DBI::db',
      $method,
      sub ($integration, $orig, $dbh, @args) {
        my $code = sub { $orig->($dbh, @args) };

        # Ineffective (DBI warns): there is no transaction to end
        return $code->()
          if $method ne 'begin_work' && _attribute($dbh, 'AutoCommit');
        return $integration->record_operation($dbh,
          $TRANSACTION_METHODS{$method}, $code);
      }
    );
  }

  # Turning AutoCommit off begins a transaction like begin_work, turning it
  # on again commits it (see DBI's AutoCommit). Every attribute of every
  # handle is stored through here: other keys, and what connect sets up, go
  # to the original without a frame of the SDK.
  $self->patch(
    'DBI',
    'DBI::common',
    'STORE',
    sub ($integration, $orig, $handle, $key, $value) {
      my $code = sub { $orig->($handle, $key, $value) };
      my $was  = _fetch($handle, 'AutoCommit');
      return $code->() if !defined $was || !$was == !$value;
      return $integration->record_operation($handle,
        $value ? 'COMMIT' : 'BEGIN', $code);
    },
    records => sub ($handle, $key, @) {
      $key eq q{AutoCommit} && !$Connecting && !$In_statement;
    }
  );

  # Statements failing to compile, which some drivers (e.g. DBD::SQLite)
  # find at prepare already. Those of do and select* are theirs.
  $self->patch(
    'DBI',
    'DBI::db',
    'prepare',
    sub ($integration, $orig, $dbh, @args) {
      return $orig->($dbh, @args) if $In_statement;
      return _noting_error(sub { $orig->($dbh, @args) }, $dbh);
    }
  );

  # Sets up the attributes passed: a handle starting with AutoCommit off is
  # no transaction begun yet, and drivers may report it off until set. A
  # failing connect raises the error of the driver handle, the last one
  # used.
  $self->patch(
    'DBI', 'DBI',
    'connect',
    sub ($integration, $orig, @args) {
      local $Connecting = 1;    ## no critic (Variables::ProhibitLocalVars)
      return _noting_error(sub { $orig->(@args) });
    }
  );

  # Called by DBI->connect, connect_cached (on a cache miss) and
  # Apache::DBI for connections actually made, not for reused ones
  $self->patch(
    'DBI',
    'DBI::dr',
    'connect',
    sub ($integration, $orig, $drh, $source, @args) {
      return $integration->_connect($drh, $source, $args[0],
        sub { $orig->($drh, $source, @args) });
    }
  );

  return;
}

# Like sentry-python's Django integration: a span "connect", with the data
# source of the statements' spans and the user, but never the password
sub _connect ($self, $drh, $source, $user, $code) {
  return $self->in_span(
    {
      op          => 'db',
      description => 'connect',
      data        => {
        _driver_data(_attribute($drh, 'Name')),
        _connection_data($source),
        (defined $user && length $user ? ('db.user' => $user) : ()),
      },
    },
    $code,
    sub ($span, $error, $dbh = undef) {
      $span->status('internal_error') if $span && !defined $error && !$dbh;
    }
  );
}

# The fetches of an execution with a span still to be sent, but not those
# fetch methods make themselves
sub _fetch_state ($sth, @) {
  return undef if $In_fetch;
  my $state = $sth->{ +_FETCH_STATE };
  return $state && $state->{span} && $state;
}

sub _fetch_wrapper ($rows_of) {
  return sub ($orig, $sth, @args) {
    my $state = _fetch_state($sth) or return $orig->($sth, @args);

    local $In_fetch = 1;    ## no critic (Variables::ProhibitLocalVars)
    my $want   = wantarray;
    my $start  = Sentry::Clock::monotonic();
    my @result = $want ? $orig->($sth, @args) : scalar $orig->($sth, @args);
    _fetched(
      $state,
      Sentry::Clock::monotonic() - $start,
      $rows_of->($sth, \@args, $want, @result)
    );
    return $want ? @result : $result[0];
  };
}

# Handles of foreign drivers (e.g. proxies) may die on storing attributes:
# their fetches are not recorded then
sub _set_fetch_state ($sth, $state) {
  local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
  my $stored = eval { $sth->{ +_FETCH_STATE } = $state; 1 };
  return !!$stored;
}

# Data on the span of the execution, which has ended by now: Sentry reads it
# when the transaction is sent
sub _fetched ($state, $seconds, $rows) {
  my $span = $state->{span} or return;
  $state->{rows}    += $rows;
  $state->{seconds} += $seconds;

  my $data = $span->data;
  $data->{'db.response.returned_rows'} = $state->{rows};
  $data->{'db.fetch.duration_ms'}      = $state->{seconds} * _MS_PER_SECOND;
  return;
}

sub _row_if_defined ($handle, $args, $want, @result) {
  return defined $result[0] ? 1 : 0;
}

# In scalar context, the value of a column, which may be NULL: the handle is
# active until a fetch finds no further row
sub _rows_of_fetchrow_array ($sth, $args, $want, @result) {
  return @result                              ? 1 : 0 if $want;
  return defined $result[0] || $sth->{Active} ? 1 : 0;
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

sub _record ($self, $dbh, $sql, $bind, $code, $on_result = undef) {
  local $In_statement = 1;    ## no critic (Variables::ProhibitLocalVars)

  # Bind values may be credentials or personal data and, unlike request
  # parameters, have no names a scrubber could judge them by
  my @params = Sentry::Scope->get_client->get_options->{record_sql_params}
    && $bind->@* ? ('db.params' => [$bind->@*]) : ();

  my $want = wantarray;
  return $self->in_span(
    _span_context(
      $dbh, defined $sql && $sql =~ $LOCKING ? 'db.lock' : 'db',
      $sql, { defined $sql ? ('db.query.text' => $sql) : (), @params },
    ),
    $code,
    sub ($span, $error, @result) {
      _note_error($dbh, $error) if defined $error;
      $self->add_query_source($span);
      $on_result->($span, $want, @result)
        if $span && $on_result && !defined $error;
      $self->_add_breadcrumb($sql, @params ? {@params} : ());
    }
  );
}

# Like sentry-python's Django integration with db_transaction_spans: what
# DBI and drivers do through methods rather than SQL of the application,
# named after the SQL it stands for. Statements and attributes DBI runs and
# stores meanwhile (e.g. begin_work turning AutoCommit off) are part of it.
sub record_operation ($self, $dbh, $operation, $code, $description = undef) {
  return $code->() if $In_statement;
  local $In_statement = 1;    ## no critic (Variables::ProhibitLocalVars)

  $description //= $operation;
  my $want = wantarray;
  return $self->in_span(
    _span_context(
      $dbh, 'db', $description, { 'db.operation.name' => $operation }
    ),
    $code,
    sub ($span, $error, @result) {
      _note_error($dbh, $error) if defined $error;

      # Without RaiseError, a failure returns false (unseen in void context)
      $span->status('internal_error')
        if $span && !defined $error && defined $want && !$result[0];
      $self->add_query_source($span);
      $self->_add_breadcrumb($description);
    }
  );
}

# Runs $code without a span, noting the error of $handle (by default the
# last one used) if it dies. Guards take arguments rather than closures:
# prepare is called often.
sub _noting_error ($code, $handle = undef) {
  my $want  = wantarray;
  my $guard = Sentry::Guard->new(\&_unwound, $handle);
  my @result;
  if    ($want)         { @result = $code->() }
  elsif (defined $want) { $result[0] = $code->() }
  else                  { $code->() }
  $guard->dismiss;
  return $want ? @result : $result[0];
}

sub _unwound ($failed, $error, $handle) {
  _note_error($handle // _last_handle(), $error) if defined $error;
  return;
}

# Under RaiseError, DBI dies with a string naming the handle's error: the
# same type for every error, so deadlocks, duplicate keys and lost
# connections of a statement would be one issue. The handle knows which
# error it was. Like the exception classes per SQLSTATE of psycopg2
# (sentry-python), the event gets the type DBI::Error[<SQLSTATE>], or
# DBI::Error[<driver>:<error code>] if the driver reports no specific
# SQLSTATE. An object a HandleError callback throws for the error (e.g.
# DBIx::Class::Exception) keeps its class: <class>[<code>]. The exception
# the application gets stays as it was.
sub _note_error ($handle, $error) {
  my $exception = Sentry::Exception->new(thrown => $error);
  my $raised    = $exception->reported;
  return if !$handle || (ref $raised && !blessed $raised);

  # Each method call makes its handle the one $DBI::err and friends read:
  # the last one is called again with a method keeping its error
  my $last = _last_handle();
  local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
  my ($err, $errstr, $state, $driver) = eval {
    ($handle->err, $handle->errstr, $handle->state, _driver_name($handle));
  };
  Sentry::Integration::Base::guarded(sub { $last->FETCH('Type') }) if $last;

  # Warnings and information (err 0 or "") are no errors; a message that
  # does not name the error is none of DBI's, e.g. an exception of the
  # application or one of DBIx::Class's own
  return
       if !$err
    || !defined $errstr
    || !length $errstr
    || index(ref $raised ? $exception->message : $raised, $errstr) < 0;

  my $code = _error_code($err, $state, $driver) // return;
  Sentry::Stacktrace::Registry->record_type($raised,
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

sub _span_context ($dbh, $op, $description, $data) {
  my $context = $Context // {};
  return {
    op          => $op,
    description => $description,
    data        => {
      __PACKAGE__->handle_data($dbh), $data->%*,
      ($context->{data} // {})->%*,
    },
    defined $context->{origin} ? (origin => $context->{origin}) : (),
  };
}

sub _add_breadcrumb ($self, $message, $data = undef) {
  return unless $self->breadcrumbs;
  $self->add_breadcrumb({
    type     => 'query',
    category => 'query',
    message  => $message,
    $data ? (data => $data) : (),
  });
  return;
}

# The database and server of $dbh, for spans of other integrations as well
sub handle_data ($class, $dbh) {
  return (
    _driver_data(_attribute($dbh, 'Driver', 'Name')),
    _connection_data(_attribute($dbh, 'Name')),
  );
}

# Like sentry-python's SQLAlchemy integration: the database and the
# module talking to it
sub _driver_data ($driver) {
  $driver //= '';
  return (
    'db.system.name' => $DB_SYSTEM{$driver} // lc $driver,
    length $driver ? ('db.driver.name' => "DBD::$driver") : (),
  );
}

# The data source after "dbi:<driver>:" is either just the database (a file
# for SQLite) or key=value pairs, separated by ";" or (DBD::Pg) by whitespace before a key,
# which may include a password. A value that looks like a URL or another
# pair may carry credentials as well and is left out. The separator matches
# only from the start of a run of spaces, which keeps it linear.
sub _connection_data ($source) {
  return ()                                if !defined $source;
  return _plain('db.namespace' => $source) if $source !~ /=/;

  my %pairs;
  for my $pair (split /;|(?<!\s)\s++(?=\w+\s*=)/, $source) {
    my ($key, $value) = map { trim($_) } split /=/, $pair, 2;
    $pairs{ lc $key } = $value if defined $value && length $key;
  }
  return (
    _plain('db.namespace'   => _first(\%pairs, qw(dbname database db))),
    _plain('server.address' => _first(\%pairs, qw(host hostname server))),
    _port(_first(\%pairs, qw(port))),
  );
}

sub _port ($port) {
  return () if !defined $port || $port !~ /\A[0-9]+\z/;
  return ('server.port' => 0+ $port);
}

sub _plain ($key, $value) {
  return () if !defined $value || $value eq '' || $value =~ m{=|@|://};
  return ($key => $value);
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

1;

=encoding utf8

=head1 NAME

Sentry::Integration::DBI - Spans and breadcrumbs for DBI statements

=head1 DESCRIPTION

Enabled by default. Records statements run via C<do>, the C<select*>
methods and C<execute> as spans (op C<db>) and breadcrumbs (category
C<query>). Connections made (by C<connect>, C<connect_cached> when it
connects, or L<Apache::DBI>) get a span C<connect> (op C<db>) with the data
of the data source and the user name passed (C<db.user>, never the
password), like sentry-python's Django integration.

Spans of queries carry the number of rows returned
(C<db.response.returned_rows>): of the C<select*> methods (unless called in
void context), and of statement handles the rows fetched after C<execute>
so far. As many drivers (e.g. L<DBD::SQLite>, L<DBD::mysql> with
C<mysql_use_result>) read rows only when they are fetched, which the span of
C<execute> does not cover, the time spent in the fetch methods is added as
C<db.fetch.duration_ms>. Fetches after the transaction has been sent are not
recorded.

Statements taking, releasing or testing locks get the op C<db.lock>
instead, so that waiting for a lock stands out from slow queries: named
locks of MySQL and MariaDB (C<GET_LOCK>, C<RELEASE_LOCK>,
C<RELEASE_ALL_LOCKS>, C<IS_FREE_LOCK>, C<IS_USED_LOCK>), advisory locks of
PostgreSQL (C<pg_advisory_lock> and its variants) and C<LOCK TABLES> /
C<UNLOCK TABLES> (C<LOCK TABLE> of PostgreSQL). They still count as queries
in Sentry's Queries insight. Spans carry the attributes sentry-python's
SQLAlchemy integration sends: C<db.system.name> (e.g. C<mysql>; sent as
C<db.system> as well, see L<Sentry::Tracing::Span/"data">),
C<db.driver.name> (e.g. C<DBD::mysql>), C<db.query.text> (the statement)
and, as far as the data source names them, C<db.namespace> (the
database), C<server.address> and C<server.port>; never its credentials. Bind values are only recorded with
L<Sentry::SDK/"record_sql_params">.

  Sentry::SDK->init({
    integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
  });

=head2 Transactions

Where a transaction begins and ends, how long its commit or rollback took
(e.g. syncing to disk, waiting for locks) and whether it was rolled back:
C<begin_work>, C<commit> and C<rollback> are spans C<BEGIN>, C<COMMIT>
and C<ROLLBACK> (op C<db>, with C<db.operation.name> and the data of the
connection) and breadcrumbs, like the transaction spans of sentry-python's
Django integration (C<db_transaction_spans>) and sentry-java's JDBC
integration, though on by default. So is turning C<AutoCommit> off
(C<BEGIN>) and on again, which commits (C<COMMIT>):

  my $was = $dbh->{AutoCommit};
  $dbh->{AutoCommit} = 0;    # span BEGIN
  $dbh->do('CALL import_orders()');
  $dbh->rollback;            # span ROLLBACK
  $dbh->{AutoCommit} = $was; # span COMMIT (of the transaction begun anew)

A commit or rollback failing gets the status C<internal_error>, also
when it returns false without C<RaiseError> (unless called in void
context); a rollback itself is no error. C<commit> and C<rollback> with
C<AutoCommit> on (ineffective) and the attributes passed to C<connect>
are not recorded. No statement is added; storing other attributes costs
some 0.2 microseconds more. Explicit SQL like
C<< $dbh->do('COMMIT') >> is a statement like any other.

=head2 Error types

With C<RaiseError>, DBI dies with a string, which Sentry would report with
the type C<Error> for every error of a statement: a deadlock, a duplicate
key and a lost connection at the same C<< $dbh->do >> would be one issue.
When DBI raises the error of a handle in C<do>, the C<select*> methods,
C<prepare>, C<execute>, C<connect> (also C<connect_cached>) or the
transaction methods, the exception is reported with a type naming the
error, as sentry-python reports psycopg2's exception class per SQLSTATE:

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

=head2 record_operation

  my $result = $integration->record_operation($dbh, 'SAVEPOINT',
    sub { $storage->_exec_svp_begin($name) }, "SAVEPOINT $name");

Records C<$code>, which does on C<$dbh> what the SQL C<$operation> would
(e.g. a method of the driver instead of SQL), as a span (op C<db>, the
description defaulting to C<$operation>, which is its
C<db.operation.name>) and breadcrumb, and returns its result in the
caller's context. Statements and operations C<$code> runs are part of it,
not recorded on their own. For integrations of modules on top of DBI
(see L<Sentry::Integration::DBIxClass>).

=head2 handle_data

  my %data = Sentry::Integration::DBI->handle_data($dbh);

The data the spans of C<$dbh> carry: C<db.system.name>,
C<db.driver.name> and, as far as the data source names them,
C<db.namespace>, C<server.address> and C<server.port>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.dbi> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
