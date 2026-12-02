package Sentry::Integration::DBI;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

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
# calling execute internally results in one span
our $In_statement;

sub install ($self) {
  for my $method (@DB_METHODS) {
    $self->patch(
      'DBI', 'DBI::db', $method,
      sub ($integration, $hub, $orig, $dbh, $statement, $attr = undef, @bind) {
        return $orig->($dbh, $statement, $attr, @bind) if $In_statement;

        my $sql = ref $statement ? $statement->{Statement} : $statement;
        return $integration->_record($hub, $dbh, $sql, \@bind,
          sub { $orig->($dbh, $statement, $attr, @bind) });
      }
    );
  }

  $self->patch(
    'DBI', 'DBI::st', 'execute',
    sub ($integration, $hub, $orig, $sth, @bind) {
      return $orig->($sth, @bind) if $In_statement;

      return $integration->_record($hub, $sth->{Database}, $sth->{Statement},
        \@bind, sub { $orig->($sth, @bind) });
    }
  );

  return;
}

sub _record ($self, $hub, $dbh, $sql, $bind, $code) {
  local $In_statement = 1;

  # Bind values may be credentials or personal data and, unlike request
  # parameters, have no names a scrubber could judge them by
  my $client = $hub->client;
  my @params
    = $client && $client->get_options->{record_sql_params} && $bind->@*
    ? ('db.params' => [$bind->@*])
    : ();

  my $driver = eval { $dbh->{Driver}{Name} } // '';
  my %data   = (
    'db.system' => $DB_SYSTEM{$driver} // lc $driver,
    (eval { $dbh->{Name} } ? ('db.name' => $dbh->{Name}) : ()),
    @params,
  );

  return $self->in_span(
    $hub,
    { op => 'db', description => $sql, data => \%data },
    $code,
    sub ($span, $error, @) {
      return unless $self->breadcrumbs;
      $hub->add_breadcrumb({
        type     => 'query',
        category => 'query',
        message  => $sql,
        (@params ? (data => {@params}) : ()),
      });
    }
  );
}

1;
