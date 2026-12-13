# The payment of an order, in a module of the application's own as the
# route's code usually is: an error raised a few calls deep in it
package My::Shop::Checkout;

use v5.36;

use JSON::PP ();
use List::Util qw(max);
use LWP::UserAgent;
use Sentry::SDK;

# dbh, log (Mojo::Log), backend (URL) and headers to pass on to it
sub new($class, %args) {
  return bless { %args }, $class;
}

sub pay($self, $order_id) {
  my $dbh = $self->{dbh};
  my $order = $dbh->selectrow_hashref(
    'SELECT id, customer_id, total FROM orders WHERE id = ?',
    undef,
    $order_id,
  ) or die "no order $order_id\n";
  $order->{items} = $dbh->selectall_arrayref(
    'SELECT sku, quantity FROM order_lines WHERE order_id = ? ORDER BY sku',
    { Slice => {} },
    $order_id,
  );
  my $customer = $dbh->selectrow_hashref(
    'SELECT id, name FROM customers WHERE id = ?',
    undef,
    $order->{customer_id},
  );

  Sentry::SDK->set_user({
    id => $customer->{id},
    username => $customer->{name},
  });
  $self->{log}->info("Paying order $order_id of $customer->{name}");
  return $self->authorize($order, $self->discount($order));
}

# Percent off, from the backend
sub discount($self, $order) {
  my $response = LWP::UserAgent->new(timeout => 5)->get(
    "$self->{backend}/discounts/$order->{id}",
    $self->{headers}->@*,
  );
  die 'discounts: ' . $response->status_line . "\n" if !$response->is_success;
  return max 0, values JSON::PP::decode_json($response->decoded_content)->%*;
}

sub authorize($self, $order, $discount) {
  my $provider = 'acme-pay';
  Sentry::SDK->set_tag(payment_provider => $provider);
  my $amount = sprintf '%.2f', $order->{total} * (100 - $discount) / 100;
  $self->{log}->warn("Order $order->{id} needs 3-D Secure at $provider");
  return $self->charge($order, $amount);
}

sub charge($self, $order, $amount) {
  my $password = 'gateway-secret';
  my @skus = map { $_->{sku} } $order->{items}->@*;
  die My::Shop::PaymentDeclined->new(
    order => $order->{id},
    amount => $amount,
    reason => 'insufficient funds',
  );
}

package My::Shop::PaymentDeclined;

use v5.36;
use overload '""' => sub ($self, @) {
  "Payment of $self->{amount} declined for order $self->{order}: $self->{reason}\n";
},
  fallback => 1;

sub new($class, %args) {
  return bless { %args }, $class;
}

1;
