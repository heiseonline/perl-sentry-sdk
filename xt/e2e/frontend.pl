# Mojolicious service, run by prefork behind nginx. Reads MySQL with
# DBD::mysql, Memcached and Redis, renders Mojolicious and Template Toolkit
# templates, calls the backend with Mojo::UserAgent and LWP::UserAgent, and
# the FastCGI and mod_perl applications with Mojo::UserAgent. The FastCGI
# application calls it back. With the profile "extended" also Elasticsearch,
# MongoDB, HTTP::Tiny, Image::Magick, programs it runs and S3-compatible
# storage with Net::Amazon::S3.
use Mojolicious::Lite -signatures;
use lib '/app/lib';
use DBI;
use GraphQL::Client;
use HTTP::Tiny;
use IPC::Open3 qw(open3);
use Image::Magick;
use LWP::UserAgent;
use List::Util qw(first);
use Mojo::JSON qw(decode_json encode_json);
use MongoDB;
use Net::Amazon::S3;
use Net::Amazon::S3::Client;
use Net::Amazon::S3::Vendor::Generic;
use My::Shop::Cache;
use My::Shop::Checkout;
use Redis;
use Search::Elasticsearch;
# Before the routes: the plugin loads the SDK only after perl compiled
# their backticks, which then run without span
use Sentry::SDK;

# Mojo::Log goes to Sentry Logs as well, the prefork manager's too
# Every outgoing request names the code that sent it, however fast
plugin SentrySDK => {
  traces_sample_rate => 1,
  enable_logs => ['MojoLog'],
  http_request_source_threshold_ms => 0,
};
plugin 'TtRenderer';
app->renderer->paths(['/app/templates']);

# For the hypnotoad service; prefork ignores it
app->config(hypnotoad => {
  listen => ['http://*:3000'],
  workers => 2,
  proxy => 1,
  pid_file => '/tmp/hypnotoad.pid',
});

my $backend = 'http://backend:5000';
my $modperl = 'http://modperl:8080';
my $web = 'http://web';

# The test finds the events of its run by this tag
hook before_dispatch => sub ($c) {
  my $run = $c->req->headers->header('X-E2E-Run') // return;
  Sentry::SDK->set_tag(e2e_run => $run);
  Sentry::SDK->set_attributes({ e2e_run => $run });
};

helper dbh => sub {
  DBI->connect_cached('dbi:mysql:database=shop;host=mysql', 'shop', 'shop', {
    RaiseError => 1,
  });
};

# Per worker: prefork forks before the first request
helper cache => sub ($c) { state $cache = My::Shop::Cache->new('frontend') };
helper redis => sub ($c) { state $redis = Redis->new(server => 'redis:6379') };

helper run_header => sub ($c) {
  ('X-E2E-Run' => $c->req->headers->header('X-E2E-Run') // '');
};

helper backend => sub ($c, $path) {
  return $c->ua->get_p("$backend$path" => { $c->run_header });
};

get '/orders/:id' => sub ($c) {
  my $id = $c->param('id');
  my $order = $c->dbh->selectrow_hashref(
    'SELECT o.id, o.total, c.id AS customer_id, c.name AS customer FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.id = ?',
    undef,
    $id,
  ) or return $c->reply->not_found;
  my $lines = $c->dbh->selectall_arrayref(
    'SELECT sku, quantity FROM order_lines WHERE order_id = ? ORDER BY sku',
    { Slice => {} },
    $id,
  );
  $c->dbh->do('UPDATE orders SET total = total WHERE id = ?', undef, $id);
  my $views = $c->redis->incr("order:views:$id");
  my $receipt = $c->cache->get_or_create("receipt:$id", 600, sub {
    $c->render_to_string(
      template => 'receipt',
      handler => 'tt',
      order => $order,
      lines => $lines,
    ) . '';
  });

  # Blocking, as older code in Mojolicious applications often is
  my $prices = LWP::UserAgent->new(timeout => 5)->get(
    "$backend/prices/$id",
    $c->run_header,
  );
  die 'prices: ' . $prices->status_line unless $prices->is_success;

  my $customer = $c->ua->get_p(
    "$web/account/?rm=customer&id=$order->{customer_id}" => { $c->run_header },
  );
  Mojo::Promise->all($c->backend("/stock/$id"), $customer)->then(
    sub ($stock, $account) {
      die 'account: ' . $account->[0]->result->code . "\n"
        unless $account->[0]->result->is_success;
      $c->render(
        template => 'order',
        order => $order,
        lines => $lines,
        prices => Mojo::JSON::decode_json($prices->content),
        stock => $stock->[0]->result->json,
        account => $account->[0]->result->body,
        receipt => $receipt,
        views => $views,
      );
    },
  )->catch(sub ($error) { $c->render(status => 502, text => "order: $error") });
};

# Called by the FastCGI application
get '/loyalty/:id' => sub ($c) {
  my $id = $c->param('id');
  my $orders = $c->dbh->selectrow_array(
    'SELECT COUNT(*) FROM orders WHERE customer_id = ?',
    undef,
    $id,
  );
  my $visits = $c->redis->incr("loyalty:visits:$id");
  $c->render(json => { orders => $orders, visits => $visits });
};

get '/recommendations/:id' => sub ($c) {
  my $id = $c->param('id');
  $c->redis->incr("recommendations:requests:$id");
  my $skus = $c->cache->get_or_create("recommendations:$id", 600, sub {
    $c->dbh->selectcol_arrayref(
      'SELECT DISTINCT l.sku FROM order_lines l JOIN orders o ON o.id = l.order_id WHERE o.customer_id <> ? ORDER BY l.sku',
      undef,
      $id,
    );
  });
  $c->render(json => { skus => $skus });
};

get '/vouchers/:code' => sub ($c) { die "voucher expired\n" };

# A template that fails while it renders
get '/coupons/:code' => sub ($c) {
  $c->render(template => 'coupon', coupon => undef);
};

# Still running when hypnotoad replaces its workers
get '/slow' => sub ($c) {
  $c->render_later;
  Mojo::IOLoop->timer(2 => sub { $c->render(text => 'done') });
};

# Calls the mod_perl application, which calls the backend
get '/reports/:id' => [id => qr/\d+/] => sub ($c) {
  $c->ua
    ->get_p("$modperl/registry/report.pl?rm=report&id=" . $c->param('id') => {
      $c->run_header
    })
    ->then(sub ($tx) {
      $c->render(
        status => $tx->result->is_success ? 200 : 502,
        text => $tx->result->body,
      );
    })
    ->catch(sub ($error) {
      $c->render(status => 502, text => "report: $error");
    });
};

get '/report-crash' => sub ($c) {
  $c->ua
    ->get_p("$modperl/registry/report.pl?rm=crash" => { $c->run_header })
    ->then(sub ($tx) {
      $c->render(
        status => $tx->result->is_success ? 200 : 502,
        text => 'report ' . $tx->result->code,
      );
    })
    ->catch(sub ($error) {
      $c->render(status => 502, text => "report: $error");
    });
};

# Logs and metrics, sent when the request has ended
get '/cart/:id' => [id => qr/\d+/] => sub ($c) {
  my $id = $c->param('id');
  $c->log->info("Cart $id checked out");
  Sentry::SDK->logger->info('Cart %s has %d items', [$id, 3], {
    'cart.value' => 59.97,
  });
  Sentry::SDK->metrics->count('cart.checkout');
  Sentry::SDK->metrics->distribution('cart.value', 59.97, { unit => 'euro' });
  $c->render(text => 'checked out');
};

# Fails a few calls deep in the application's code, after queries, a call
# to the backend and logs: an error with breadcrumbs, user and tags
get '/payments/:id' => [id => qr/\d+/] => sub ($c) {
  My::Shop::Checkout->new(
    dbh => $c->dbh,
    log => $c->log,
    backend => $backend,
    headers => [$c->run_header],
  )->pay($c->param('id'));
  $c->render(text => 'paid');
};

# A Perl program run with backticks, as many applications still do: it
# continues the trace of the request
get '/labels/:id' => [id => qr/\d+/] => sub ($c) {
  my ($run) = ($c->req->headers->header('X-E2E-Run') // '') =~ /\A([\w-]*)\z/;
  my $id = $c->param('id');
  my $label = `perl /app/bin/shipping-label.pl $id $run`;
  $c->render(text => $label);
};

# Offers behind feature flags, one evaluated while pricing: the error has
# both, each span the ones evaluated in it
get '/offers/:id' => [id => qr/\d+/] => sub ($c) {
  Sentry::SDK->add_feature_flag('free-shipping' => !!0);
  my $pricing = Sentry::SDK->start_span({
    name => 'price offer',
    attributes => { 'sentry.op' => 'function' },
  });
  Sentry::SDK->add_feature_flag('new-pricing' => !!1);
  $pricing->end;
  die 'offer ' . $c->param('id') . " expired\n";
};

# The stock report: under a named lock, so that only one runs at a time,
# rows read as fetched (mysql_use_result), and a statement slow enough for
# Sentry to show where in the code it was run
get '/stock-report' => sub ($c) {
  my $dbh = $c->dbh;
  $dbh->selectrow_array(q{SELECT GET_LOCK('stock-report', 5)});
  my $sth = $dbh->prepare('SELECT sku, quantity FROM stock ORDER BY sku', {
    mysql_use_result => 1,
  });
  $sth->execute;
  my @lines;
  while (my $row = $sth->fetchrow_arrayref) {
    push @lines, "$row->[0]: $row->[1]";
  }
  my $valued = valued_skus($dbh);
  $dbh->selectrow_array(q{SELECT RELEASE_LOCK('stock-report')});
  $c->render(text => join("\n", @lines, "valued: $valued") . "\n");
};

sub valued_skus($dbh) {
  my ($count) = $dbh->selectrow_array(
    'SELECT COUNT(*) FROM prices WHERE SLEEP(0.1) = 0',
  );
  return $count;
}

# The carrier's GraphQL API, asked without an operation name: it answers
# with errors, which the application ends the request with, as JSON
get '/parcels/:id' => [id => qr/\d+/] => sub ($c) {
  my $carrier = GraphQL::Client->new(url => "$backend/graphql");
  my $response = $carrier->execute(
    'query ShipmentStatus($id: ID!) { shipment(id: $id) { status } }',
    { id => $c->param('id') },
    undef,
    {
      headers => {
        $c->run_header,
        Authorization => "Bearer $ENV{CARRIER_TOKEN}",
      },
    },
  );
  die encode_json({
    parcel => 0 + $c->param('id'),
    errors => $response->{errors},
  }) . "\n"
    if $response->{errors};
  $c->render(json => $response->{data});
};

get '/checkout' => sub ($c) {
  $c->backend('/pay')->then(sub ($tx) {
    $c->render(
      status => $tx->result->is_success ? 200 : 502,
      text => 'payment ' . $tx->result->code,
    );
  })->catch(sub ($error) {
    $c->render(status => 502, text => "payment: $error");
  });
};

# Beyond the common stack, with the profile "extended": the search index in
# Elasticsearch, reviews in MongoDB, prices through HTTP::Tiny
helper elasticsearch => sub ($c) {
  state $es = Search::Elasticsearch->new(
    nodes => 'elasticsearch:9200',
    client => '8_0::Direct',
  );
};
helper mongo => sub ($c) {
  state $mongo = MongoDB->connect('mongodb://mongo:27017');
};

get '/search/:term' => sub ($c) {
  my $es = $c->elasticsearch;
  if (!$es->indices->exists(index => 'products')) {
    $es->index(
      index => 'products',
      id => $_->[0],
      body => { name => $_->[1] },
      refresh => 'true',
    ) for [1, 'Books'], [2, 'Music'];
  }
  my $hits =
    $es->search(index => 'products', body => {
      query => { match => { name => $c->param('term') } },
    })->{hits}{hits};
  my $reviews = $c->mongo->ns('shop.reviews');
  $reviews->update_one(
    { product => 1 },
    { '$setOnInsert' => { stars => 5 } },
    { upsert => 1 },
  );
  my @products = map {
    {
      id => $_->{_id},
      name => $_->{_source}{name},
      reviews => $reviews->count_documents({ product => 0 + $_->{_id} }),
    }
  } @$hits;
  my $prices = HTTP::Tiny->new(timeout => 5)->get("$backend/prices/2", {
    headers => { $c->run_header },
  });
  die "prices: $prices->{status}\n" unless $prices->{success};
  $c->render(json => {
    products => \@products,
    prices => decode_json($prices->{content}),
  });
};

# A product without reviews fails: its error has the MongoDB breadcrumbs
get '/reviews/:id' => [id => qr/\d+/] => sub ($c) {
  my $id = $c->param('id');
  my $review = $c->mongo->ns('shop.reviews')->find_one({ product => 0 + $id });
  die "no review of product $id\n" if !$review;
  $c->render(json => { stars => $review->{stars} });
};

# Invoices in S3-compatible storage, through both APIs of Net::Amazon::S3
sub storage($secret) {
  return Net::Amazon::S3->new(
    vendor => Net::Amazon::S3::Vendor::Generic->new(
      host => 'storage:9000',
      use_https => 0,
      use_virtual_host => 0,
      authorization_method => 'Net::Amazon::S3::Signature::V4',
      default_region => 'us-east-1',
    ),
    aws_access_key_id => 'shop',
    aws_secret_access_key => $secret,
    retry => 0,
  );
}

# The classic API, which returns false when a request fails
helper s3 => sub ($c) { state $s3 = storage('e2e-secret-storage') };

# The client API, which dies, here with a secret rotated since
helper mirror => sub ($c) {
  state $mirror = Net::Amazon::S3::Client->new(
    s3 => storage('e2e-secret-rotated'),
  );
};

# Stores the invoice under a key no one can guess, archives a copy, and
# looks for a reminder, which there is none of
get '/invoices/:id' => [id => qr/\d+/] => sub ($c) {
  my $s3 = $c->s3;
  my $buckets = $s3->buckets or die 's3: ' . $s3->errstr;
  my $bucket =
    (first { $_->bucket eq 'invoices' } $buckets->{buckets}->@*) //
    $s3->add_bucket({ bucket => 'invoices' }) //
    die 's3: ' . $s3->errstr;
  my $id = $c->param('id');
  my $key = sprintf 'orders/%d/%s.pdf',
    $id,
    join '', map { sprintf '%04x', rand 0x10000 } 1 .. 8;
  $bucket->add_key($key, "%PDF-1.4 invoice $id", {
    content_type => 'application/pdf',
  }) or die 's3: ' . $s3->errstr;
  $bucket->head_key($key) or die 's3: ' . $s3->errstr;
  $bucket->copy_key("archive/$key", "/invoices/$key") or
    die 's3: ' . $s3->errstr;
  my $reminder = $bucket->get_key("orders/$id/reminder.pdf");
  $c->render(json => { stored => \1, reminder => $reminder ? \1 : \0 });
};

# Mirrors an invoice, which the storage refuses: the signature does not match
get '/mirrors/:id' => [id => qr/\d+/] => sub ($c) {
  my $id = $c->param('id');
  $c->mirror
    ->bucket(name => 'invoices')
    ->object(key => "mirror/orders/$id.pdf", content_type => 'application/pdf')
    ->put("%PDF-1.4 invoice $id");
  $c->render(text => 'mirrored');
};

# Thumbnails with Image::Magick, their stock note from programs it runs
get '/thumbnails/:id' => [id => qr/\d+/] => sub ($c) {
  my $image = Image::Magick->new(size => '64x64');
  $image->Read('xc:white');
  $image->Annotate(text => $c->param('id'), pointsize => 20, x => 20, y => 40);
  $image->Resize(geometry => '32x32');
  # The watermark is missing: Read returns the error, the thumbnail goes without
  my $watermark = Image::Magick->new;
  $image->Composite(image => $watermark, gravity => 'SouthEast')
    if !$watermark->Read('/app/watermark.png');
  chomp(my $kernel = `uname -s`);
  my $pid = open3(my $in, my $out, undef, 'sort', '-n');
  print $in "$_\n" for 3, 1, 2;
  close $in;
  my @sorted = map {
    chomp;
    $_;
  } <$out>;
  waitpid $pid, 0;
  $c->res->headers->header('X-Stock' => join(',', @sorted) . " on $kernel");
  $c->render(
    data => ($image->ImageToBlob(magick => 'png'))[0],
    format => 'png',
  );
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
<p>Total <%= $order->{total} %>, viewed <%= $views %> times</p>
%== $receipt
%== $account
