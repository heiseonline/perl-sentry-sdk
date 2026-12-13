# The warehouse's stock, changed in database transactions the ways
# applications do: DBIx::Class's txn_do inside Try::Tiny, txn_begin with
# the commit in another method, plain DBI with AutoCommit off, and rows
# locked with SELECT ... FOR UPDATE
package My::Shop::Warehouse;

use v5.36;

use DBI;
use My::Shop::Schema;
use Try::Tiny;

sub new($class) {
  return bless { schema => My::Shop::Schema->connect_shop }, $class;
}

sub dbh($self) {
  return DBI->connect_cached(
    'dbi:MariaDB:database=shop;host=mysql',
    'shop',
    'shop',
    { RaiseError => 1, PrintError => 0 },
  );
}

# Moves stock from one SKU to another in one transaction; an unknown SKU
# fails in the middle, after the first statements, and rolls them back.
# Returns whether it moved.
sub transfer($self, $from, $to, $quantity) {
  my $schema = $self->{schema};
  return try {
    $schema->txn_do(\&_transfer, $schema, $from, $to, $quantity);
    1;
  }
    catch {
      warn "transfer failed: $_";
      0;
    };
}

sub _transfer($schema, $from, $to, $quantity) {
  my $stock = $schema->resultset('Stock');
  $stock->find($from)->update({ quantity => \['quantity - ?', $quantity] });
  $schema->resultset('StockMove')->create({
    sku => $from,
    quantity => -$quantity,
    note => "to $to",
  });
  my $target = $stock->find($to) or die "unknown SKU $to\n";
  $target->update({ quantity => \['quantity + ?', $quantity] });
  $schema->resultset('StockMove')->create({
    sku => $to,
    quantity => $quantity,
    note => "from $from",
  });
  return;
}

# A delivery: received here, booked and committed by book
sub receive($self, $sku, $quantity) {
  my $schema = $self->{schema};
  $schema->txn_begin;
  $schema->resultset('StockMove')->create({
    sku => $sku,
    quantity => $quantity,
    note => 'delivery',
  });
  return $self->book($sku, $quantity);
}

sub book($self, $sku, $quantity) {
  my $schema = $self->{schema};
  $schema
    ->resultset('Stock')
    ->find($sku)
    ->update({ quantity => \['quantity + ?', $quantity] });
  $schema->txn_commit;
  return;
}

# A stocktake that only counts: reserves through the stored procedure,
# counts into a temporary table, and rolls everything back
sub stocktake($self, $sku) {
  my $dbh = $self->dbh;
  $dbh->{AutoCommit} = 0;
  $dbh->do('CALL reserve_stock(?, ?)', undef, $sku, 1);
  $dbh->do('CREATE TEMPORARY TABLE counted AS SELECT sku, quantity FROM stock');
  my ($counted) = $dbh->selectrow_array(
    'SELECT quantity FROM counted WHERE sku = ?',
    undef,
    $sku,
  );
  $dbh->do('DROP TEMPORARY TABLE counted');
  $dbh->rollback;
  $dbh->{AutoCommit} = 1;
  return $counted;
}

# Locks the row of the SKU, holds it for $hold seconds and commits: a
# second caller's SELECT ... FOR UPDATE waits for the commit
sub recount($self, $sku, $hold) {
  my $dbh = $self->dbh;
  $dbh->begin_work;
  my ($quantity) = $dbh->selectrow_array(
    'SELECT quantity FROM stock WHERE sku = ? FOR UPDATE',
    undef,
    $sku,
  );
  select undef, undef, undef, $hold if $hold;
  $dbh->do(
    'UPDATE stock SET quantity = ? WHERE sku = ?',
    undef,
    $quantity,
    $sku,
  );
  $dbh->commit;
  return $quantity;
}

1;
