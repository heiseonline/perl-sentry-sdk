package Fixture::DBI;
use Sentry::Internal::Base;

# Fixture of t/integration-dbi.t: the test asserts its lines literally;
# change both together. Application code using DBI.

# A query, for query source
sub user_names ($dbh) {
  return $dbh->selectall_arrayref('SELECT name FROM users');
}

# A query of an anonymous subroutine
sub anonymous_query () {
  return sub ($dbh, $sql) { $dbh->selectall_arrayref($sql) };
}

# Statements DBI fails, each on a line of its own
sub insert_duplicate ($dbh) {
  return $dbh->do('INSERT INTO ids VALUES (1)');
}

sub fetch_missing_field ($sth) {
  return $sth->fetchall_hashref('nope');
}

sub query_missing_table ($dbh) {
  return $dbh->do('SELECT * FROM nope');
}

sub execute_too_few ($sth) {
  return $sth->execute(1);
}

sub warn_missing_table ($dbh) {
  return $dbh->do('SELECT * FROM nope');
}

sub prepare_invalid ($dbh) {
  return $dbh->prepare('SELEKT 1');
}

sub connect_croaking ($source) {
  return DBI->connect($source, '', '', { RaiseError => 1, PrintError => 0 });
}

sub connect_carping ($source) {
  return DBI->connect($source, '', '', { RaiseError => 0, PrintError => 1 });
}

sub disable_auto_commit ($dbh) {
  return $dbh->{AutoCommit} = 0;
}

sub begin_work ($dbh) {
  return $dbh->begin_work;
}

# A HandleError callback dying itself
sub error_handler () {
  return sub (@) { die 'handled' };
}

1;
