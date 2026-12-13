package My::Shop::Schema::Result::Customer;

use strict;
use warnings;
use parent 'DBIx::Class::Core';

__PACKAGE__->table('customers');
__PACKAGE__->add_columns(qw(id name));
__PACKAGE__->set_primary_key('id');
__PACKAGE__->has_many(
  orders => 'My::Shop::Schema::Result::Order',
  'customer_id',
);

1;
