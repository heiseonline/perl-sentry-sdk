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
# calling execute internally results in one span. Dynamically scoped, so that
# it is reset however the statement ends.
our $In_statement;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {
  for my $method (@DB_METHODS) {
    $self->patch(
      'DBI',
      'DBI::db',
      $method,
      sub ($integration, $hub, $orig, $dbh, $statement, $attr = undef, @bind)
      {
        return $orig->($dbh, $statement, $attr, @bind) if $In_statement;

        my $sql = ref $statement ? $statement->{Statement} : $statement;
        return $integration->_record($hub, $dbh, $sql, \@bind,
          sub { $orig->($dbh, $statement, $attr, @bind) });
      }
    );
  }

  $self->patch(
    'DBI',
    'DBI::st',
    'execute',
    sub ($integration, $hub, $orig, $sth, @bind) {
      return $orig->($sth, @bind) if $In_statement;

      return $integration->_record($hub, $sth->{Database}, $sth->{Statement},
        \@bind, sub { $orig->($sth, @bind) });
    }
  );

  return;
}

sub _record ($self, $hub, $dbh, $sql, $bind, $code) {
  local $In_statement = 1;    ## no critic (Variables::ProhibitLocalVars)

  # Bind values may be credentials or personal data and, unlike request
  # parameters, have no names a scrubber could judge them by
  my $client = $hub->client;
  my @params
    = $client
    && $client->get_options->{record_sql_params}
    && $bind->@* ? ('db.params' => [$bind->@*]) : ();

  my $driver = _attribute($dbh, 'Driver', 'Name') // '';
  my $name   = _attribute($dbh, 'Name');
  my %data   = (
    'db.system' => $DB_SYSTEM{$driver} // lc $driver,
    ($name ? ('db.name' => $name) : ()), @params,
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
methods and C<execute> as spans (op C<db>, with C<db.system> and C<db.name>)
and breadcrumbs (category C<query>). Bind values are only recorded with
L<Sentry::SDK/"record_sql_params">.

  Sentry::SDK->init({
    integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
  });

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
