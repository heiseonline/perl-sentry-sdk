package My::Shop::Schema::Result::Order;

use strict;
use warnings;
use parent 'DBIx::Class::Core';

__PACKAGE__->table('orders');
__PACKAGE__->add_columns(qw(id customer_id total));
__PACKAGE__->set_primary_key('id');
__PACKAGE__->belongs_to(
  customer => 'My::Shop::Schema::Result::Customer',
  'customer_id',
);

1;
