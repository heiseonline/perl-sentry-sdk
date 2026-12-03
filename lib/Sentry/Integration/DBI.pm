package Sentry::Integration::DBI;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::Scope ();
use Sentry::Util  qw(trim);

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

# Set while a statement is recorded, so that e.g. selectall_arrayref
# calling execute internally results in one span. Dynamically scoped, so that
# it is reset however the statement ends.
our $In_statement;    ## no critic (Variables::ProhibitPackageVars)

sub origin ($self) {'auto.db.dbi'}

sub install ($self) {
  for my $method (@DB_METHODS) {
    $self->patch(
      'DBI',
      'DBI::db',
      $method,
      sub ($integration, $orig, $dbh, $statement, $attr = undef, @bind) {
        return $orig->($dbh, $statement, $attr, @bind) if $In_statement;

        my $sql = ref $statement ? $statement->{Statement} : $statement;
        return $integration->_record($dbh, $sql, \@bind,
          sub { $orig->($dbh, $statement, $attr, @bind) });
      }
    );
  }

  $self->patch(
    'DBI',
    'DBI::st',
    'execute',
    sub ($integration, $orig, $sth, @bind) {
      return $orig->($sth, @bind) if $In_statement;

      return $integration->_record($sth->{Database}, $sth->{Statement},
        \@bind, sub { $orig->($sth, @bind) });
    }
  );

  # Called by DBI->connect, connect_cached (on a cache miss) and
  # Apache::DBI for connections actually made, not for reused ones
  $self->patch(
    'DBI',
    'DBI::dr',
    'connect',
    sub ($integration, $orig, $drh, $source, @args) {
      return $integration->_connect($drh, $source,
        sub { $orig->($drh, $source, @args) });
    }
  );

  return;
}

# Like sentry-python's Django integration: a span "connect", with the data
# source of the statements' spans but never the user name or credentials
sub _connect ($self, $drh, $source, $code) {
  return $self->in_span(
    {
      op          => 'db',
      description => 'connect',
      data        => {
        'db.system' => _system(_attribute($drh, 'Name')),
        _connection_data($source),
      },
    },
    $code,
    sub ($span, $error, $dbh = undef) {
      $span->status('internal_error') if $span && !defined $error && !$dbh;
    }
  );
}

sub _record ($self, $dbh, $sql, $bind, $code) {
  local $In_statement = 1;    ## no critic (Variables::ProhibitLocalVars)

  # Bind values may be credentials or personal data and, unlike request
  # parameters, have no names a scrubber could judge them by
  my @params = Sentry::Scope->get_client->get_options->{record_sql_params}
    && $bind->@* ? ('db.params' => [$bind->@*]) : ();

  my %data = (
    'db.system' => _system(_attribute($dbh, 'Driver', 'Name')),
    _connection_data(_attribute($dbh, 'Name')), @params,
  );

  return $self->in_span(
    { op => 'db', description => $sql, data => \%data },
    $code,
    sub ($span, $error, @) {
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

sub _system ($driver) {
  $driver //= '';
  return $DB_SYSTEM{$driver} // lc $driver;
}

# The data source after "dbi:<driver>:" is either just the database (a file
# for SQLite) or key=value pairs, separated by ";" or (DBD::Pg) by whitespace before a key,
# which may include a password. A value that looks like a URL or another
# pair may carry credentials as well and is left out. The separator matches
# only from the start of a run of spaces, which keeps it linear.
sub _connection_data ($source) {
  return ()                           if !defined $source;
  return _plain('db.name' => $source) if $source !~ /=/;

  my %pairs;
  for my $pair (split /;|(?<!\s)\s++(?=\w+\s*=)/, $source) {
    my ($key, $value) = map { trim($_) } split /=/, $pair, 2;
    $pairs{ lc $key } = $value if defined $value && length $key;
  }
  return (
    _plain('db.name'        => _first(\%pairs, qw(dbname database db))),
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
of the data source, like sentry-python's Django integration. Spans carry C<db.system> and, as far as the data source names
them, C<db.name>, C<server.address> and C<server.port>; never its
credentials. Bind values are only recorded with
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
