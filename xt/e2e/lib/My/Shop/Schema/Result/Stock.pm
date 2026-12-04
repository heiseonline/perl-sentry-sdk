package My::Shop::Schema::Result::Stock;

use strict;
use warnings;
use parent 'DBIx::Class::Core';

__PACKAGE__->table('stock');
__PACKAGE__->add_columns(qw(sku quantity));
__PACKAGE__->set_primary_key('sku');

1;
