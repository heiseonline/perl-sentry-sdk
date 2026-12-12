package Fixture::NetLDAP;
use Sentry::Internal::Base;

# Fixture of t/integration-net-ldap.t: the test asserts its lines literally;
# change both together.

# An operation of the application, for query source
sub find_user ($ldap, $uid) {
  return $ldap->search(base => 'dc=example,dc=com', filter => "(uid=$uid)");
}

1;
