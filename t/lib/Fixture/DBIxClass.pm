package Fixture::DBIxClass;
use Sentry::Internal::Base;

# Fixture of t/integration-dbix-class.t: the test asserts its lines
# literally; change both together. Application code using DBIx::Class.

sub in_transaction ($schema, $code) {
  return $schema->txn_do($code, $schema);
}

sub create ($users, $row) {
  return $users->create($row);
}

sub create_in_transaction ($schema, $users, $row) {
  return $schema->txn_do(sub { $users->create($row) });
}

1;
