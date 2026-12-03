package Sentry::Integration::DBI;
use Sentry::Base 'Sentry::Integration::Base';

use List::Util                   qw(sum0);
use Sentry::Integration::Patcher ();
use Sentry::Scope                ();
use Scalar::Util                 qw(weaken);
use Sentry::Util                 qw(trim);
use Time::HiRes                  qw(time);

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

# Database handle methods that run a statement. Drivers implement some of
# them in C without calling DBI::st::execute, so they are recorded too.
my @DB_METHODS = qw(
  do selectall_arrayref selectall_hashref selectcol_arrayref
  selectrow_array selectrow_arrayref selectrow_hashref
);

use constant _MS_PER_SECOND => 1000;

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

# Where a statement handle keeps the span of its execution and what has
# been fetched since; DBI reserves private_* attributes for such uses
use constant _FETCH_STATE => 'private_sentry_fetch';

sub origin ($self) {'auto.db.dbi'}

sub install ($self) {
  for my $method (@DB_METHODS) {
    $self->patch(
      'DBI',
      'DBI::db',
      $method,
      sub ($integration, $orig, $dbh, $statement, $attr = undef, @bind) {
        return $orig->($dbh, $statement, $attr, @bind) if $In_statement;

        my $sql     = ref $statement ? $statement->{Statement} : $statement;
        my $rows_of = $SELECTED_ROWS{$method};
        return $integration->_record(
          $dbh, $sql,
          \@bind,
          sub { $orig->($dbh, $statement, $attr, @bind) },
          $rows_of && sub ($span, $want, @result) {

            # Called in void context, the result is unknown
            return if !defined $want;
            my $rows = $rows_of->($dbh, [$statement, $attr], $want, @result);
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
    my $start  = time;
    my @result = $want ? $orig->($sth, @args) : scalar $orig->($sth, @args);
    _fetched($state, time - $start, $rows_of->($sth, \@args, $want, @result));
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

  my $context = $Context // {};
  my %data    = (
    _driver_data(_attribute($dbh, 'Driver', 'Name')),
    defined $sql ? ('db.query.text' => $sql) : (),
    _connection_data(_attribute($dbh, 'Name')),
    @params,
    ($context->{data} // {})->%*,
  );

  my $want = wantarray;
  return $self->in_span(
    {
      op          => defined $sql && $sql =~ $LOCKING ? 'db.lock' : 'db',
      description => $sql,
      data        => \%data,
      defined $context->{origin} ? (origin => $context->{origin}) : (),
    },
    $code,
    sub ($span, $error, @result) {
      $self->add_query_source($span);
      $on_result->($span, $want, @result)
        if $span && $on_result && !defined $error;
      return unless $self->breadcrumbs;
      $self->add_breadcrumb({
        type     => 'query',
        category => 'query',
        message  => $sql,
        (@params ? (data => {@params}) : ()),
      });
    }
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
SQLAlchemy integration sends: C<db.system.name> (e.g. C<mysql>),
C<db.driver.name> (e.g. C<DBD::mysql>), C<db.query.text> (the statement)
and, as far as the data source names them, C<db.namespace> (the
database), C<server.address> and C<server.port>; never its credentials. Bind values are only recorded with
L<Sentry::SDK/"record_sql_params">.

  Sentry::SDK->init({
    integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
  });

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.db.dbi> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
