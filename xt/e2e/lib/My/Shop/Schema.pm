# DBIx::Class schema of the shop's customers and orders, for the
# integrations beyond plain DBI
package My::Shop::Schema;

use strict;
use warnings;
use parent 'DBIx::Class::Schema';

__PACKAGE__->load_namespaces;

sub connect_shop {
  my ($class) = @_;
  return $class->connect('dbi:mysql:database=shop;host=mysql', 'shop', 'shop', {
    RaiseError => 1,
  });
}

1;
