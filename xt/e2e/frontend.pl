# Mojolicious service, run by prefork behind nginx. Reads MySQL with
# DBD::mysql and Redis, renders a template, calls the backend with
# Mojo::UserAgent and LWP::UserAgent, and the FastCGI and mod_perl
# applications with Mojo::UserAgent. The FastCGI application calls it back.
use Mojolicious::Lite -signatures;
use DBI;
use LWP::UserAgent;
use Redis;

plugin SentrySDK => { traces_sample_rate => 1 };

my $backend = 'http://backend:5000';
my $modperl = 'http://modperl:8080';
my $web     = 'http://web';

# The test finds the events of its run by this tag
hook before_dispatch => sub ($c) {
  my $run = $c->req->headers->header('X-E2E-Run') // return;
  Sentry::SDK->set_tag(e2e_run => $run);
};

helper dbh => sub {
  DBI->connect_cached('dbi:mysql:database=shop;host=mysql', 'shop', 'shop', { RaiseError => 1 });
};

helper run_header => sub ($c) { ('X-E2E-Run' => $c->req->headers->header('X-E2E-Run') // '') };

helper backend => sub ($c, $path) {
  return $c->ua->get_p("$backend$path" => { $c->run_header });
};

get '/orders/:id' => sub ($c) {
  my $id = $c->param('id');
  my $order = $c->dbh->selectrow_hashref(
    'SELECT o.id, o.total, c.id AS customer_id, c.name AS customer FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.id = ?',
    undef, $id)
    or return $c->reply->not_found;
  my $lines = $c->dbh->selectall_arrayref('SELECT sku, quantity FROM order_lines WHERE order_id = ? ORDER BY sku',
    { Slice => {} }, $id);
  $c->dbh->do('UPDATE orders SET total = total WHERE id = ?', undef, $id);

  # Blocking, as older code in Mojolicious applications often is
  my $prices = LWP::UserAgent->new(timeout => 5)->get("$backend/prices/$id", $c->run_header);
  die 'prices: ' . $prices->status_line unless $prices->is_success;

  my $customer = $c->ua->get_p("$web/account/?rm=customer&id=$order->{customer_id}" => { $c->run_header });
  Mojo::Promise->all($c->backend("/stock/$id"), $customer)->then(sub ($stock, $account) {
    die 'account: ' . $account->[0]->result->code . "\n" unless $account->[0]->result->is_success;
    $c->render(template => 'order', order => $order, lines => $lines,
      prices => Mojo::JSON::decode_json($prices->content), stock => $stock->[0]->result->json,
      account => $account->[0]->result->body);
  })->catch(sub ($error) { $c->render(status => 502, text => "order: $error") });
};

# Called by the FastCGI application
get '/loyalty/:id' => sub ($c) {
  my $id     = $c->param('id');
  my $orders = $c->dbh->selectrow_array('SELECT COUNT(*) FROM orders WHERE customer_id = ?', undef, $id);
  my $visits = Redis->new(server => 'redis:6379')->incr("loyalty:visits:$id");
  $c->render(json => { orders => $orders, visits => $visits });
};

get '/recommendations/:id' => sub ($c) {
  my $skus = $c->dbh->selectcol_arrayref(
    'SELECT DISTINCT l.sku FROM order_lines l JOIN orders o ON o.id = l.order_id WHERE o.customer_id <> ? ORDER BY l.sku',
    undef, $c->param('id'));
  $c->render(json => { skus => $skus });
};

get '/vouchers/:code' => sub ($c) { die "voucher expired\n" };

# Calls the mod_perl application, which calls the backend
get '/reports/:id' => [id => qr/\d+/] => sub ($c) {
  $c->ua->get_p("$modperl/registry/report.pl?rm=report&id=" . $c->param('id') => { $c->run_header })->then(sub ($tx) {
    $c->render(status => $tx->result->is_success ? 200 : 502, text => $tx->result->body);
  })->catch(sub ($error) { $c->render(status => 502, text => "report: $error") });
};

get '/report-crash' => sub ($c) {
  $c->ua->get_p("$modperl/registry/report.pl?rm=crash" => { $c->run_header })->then(sub ($tx) {
    $c->render(status => $tx->result->is_success ? 200 : 502, text => 'report ' . $tx->result->code);
  })->catch(sub ($error) { $c->render(status => 502, text => "report: $error") });
};

get '/checkout' => sub ($c) {
  $c->backend('/pay')->then(sub ($tx) {
    $c->render(status => $tx->result->is_success ? 200 : 502, text => 'payment ' . $tx->result->code);
  })->catch(sub ($error) { $c->render(status => 502, text => "payment: $error") });
};

app->start;

__DATA__

@@ order.html.ep
<h1>Order <%= $order->{id} %> of <%= $order->{customer} %></h1>
<ul>
% for my $line (@$lines) {
  <li><%= $line->{quantity} %> × <%= $line->{sku} %> at <%= $prices->{ $line->{sku} } %>,
    <%= $stock->{ $line->{sku} } ? 'in stock' : 'sold out' %></li>
% }
</ul>
<p>Total <%= $order->{total} %></p>
%== $account
