# Code of a classic script (#!perl -w): warnings by $^W, no pragma
package Fixture::HostTransparency::Classic;

# The warnings of a wrapped DBI call with $^W on and off
sub warnings_by_dash_w {
  my ($dbh) = @_;
  my @warned;
  local $SIG{__WARN__} = sub { push @warned, $_[0] };
  for my $on (1, 0) {
    local $^W = $on;
    $dbh->selectall_arrayref('SELECT 1', { MaxRows => 'many' });
  }
  return \@warned;
}

1;
