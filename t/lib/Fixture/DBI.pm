package Fixture::DBI;
use Sentry::Internal::Base;

# Fixture of t/integration-dbi.t: the test asserts its lines literally;
# change both together.

# Application code running a query, for query source
sub user_names ($dbh) {
  return $dbh->selectall_arrayref('SELECT name FROM users');
}

1;
