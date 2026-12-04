package My::Shop::Schema::Result::StockMove;

use strict;
use warnings;
use parent 'DBIx::Class::Core';

__PACKAGE__->table('stock_moves');
__PACKAGE__->add_columns(qw(id sku quantity note));
__PACKAGE__->set_primary_key('id');

1;
