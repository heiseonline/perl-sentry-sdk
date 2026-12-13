# PSGI service that reads MySQL with DBD::MariaDB, answers SOAP requests
# and sends a metric
use strict;
use warnings;
use DBI;
use JSON::PP qw(encode_json);
use Plack::Builder;
use Try::Tiny;
use lib '/app/lib';
use My::Shop::Warehouse;

sub dbh {
  return DBI->connect_cached(
    'dbi:MariaDB:database=shop;host=mysql',
    'shop',
    'shop',
    { RaiseError => 1 },
  );
}

# sku => value of the lines of an order
sub by_sku {
  my ($table, $column, $order_id) = @_;
  my $rows = dbh()->selectall_arrayref(
    "SELECT t.sku, t.$column FROM $table t JOIN order_lines l ON l.sku = t.sku WHERE l.order_id = ?",
    undef,
    $order_id,
  );
  Sentry::SDK->metrics->gauge('order.lines', scalar @$rows, {
    attributes => { table => $table },
  });
  return [
    200,
    ['Content-Type' => 'application/json'],
    [encode_json({ map { $_->[0] => 0 + $_->[1] } @$rows })],
  ];
}

# A SOAP service as older partner systems offer them: the rate of a country
sub tax_rate {
  my ($env) = @_;
  $env->{'psgi.input'}->read(my $request, $env->{CONTENT_LENGTH} // 0);
  my ($country) = $request =~ m{<country[^>]*>(\w+)</country>};
  my $rate = { DE => 19, AT => 20 }->{$country // ''} // 0;
  return [200, ['Content-Type' => 'text/xml; charset=utf-8'], [<<"XML"]];
<?xml version="1.0" encoding="UTF-8"?>
<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
<soap:Body><rateResponse xmlns="urn:Example/Tax"><rate>$rate</rate></rateResponse></soap:Body>
</soap:Envelope>
XML
}

# An error of the application, carrying the one it was caused by
package My::Shop::ReturnFailed {
  use overload '""' => sub { $_[0]{message} }, fallback => 1;
  sub new {
    my ($class, %args) = @_;
    return bless { %args }, $class;
  }
  sub cause {
    return $_[0]{cause};
  }
}

# Fails at the carrier, caught and rethrown as the application's error:
# one event of both
sub return_order {
  my ($id) = @_;
  try {
    die "carrier refused the pickup\n";
  } catch {
    die My::Shop::ReturnFailed->new(
      message => "return of order $id failed\n",
      cause => $_,
    );
  };
}

# The carrier's GraphQL API, which knows no shipment
sub carrier_graphql {
  my ($env) = @_;
  $env->{'psgi.input'}->read(my $body, $env->{CONTENT_LENGTH} // 0);
  my $id = (JSON::PP::decode_json($body)->{variables} // {})->{id} // '?';
  return [
    200,
    ['Content-Type' => 'application/json'],
    [
      encode_json({
        data => { shipment => undef },
        errors => [{ message => "no shipment $id", path => ['shipment'] }],
      }),
    ],
  ];
}

# Per worker: Starman forks before the first request
my $warehouse;
sub warehouse {
  return $warehouse //= My::Shop::Warehouse->new;
}

sub text {
  my ($status, $text) = @_;
  return [$status, ['Content-Type' => 'text/plain'], ["$text\n"]];
}

my $app = sub {
  my ($env) = @_;
  Sentry::SDK->set_tag(e2e_run => $env->{HTTP_X_E2E_RUN})
    if $env->{HTTP_X_E2E_RUN};
  Sentry::SDK->set_attributes({ e2e_run => $env->{HTTP_X_E2E_RUN} })
    if $env->{HTTP_X_E2E_RUN};

  my $path = $env->{PATH_INFO};
  return by_sku(stock => 'quantity', $1) if $path =~ m{\A/stock/(\d+)\z};
  return by_sku(prices => 'price', $1) if $path =~ m{\A/prices/(\d+)\z};
  return by_sku(discounts => 'percent', $1) if $path =~ m{\A/discounts/(\d+)\z};
  die "card declined\n" if $path eq '/pay';
  die "refund rejected\n" if $path eq '/refunds';
  return [200, ['Content-Type' => 'application/json'], ['{"reserved":true}']]
    if $path =~ m{\A/reservations/\d+\z};
  return tax_rate($env) if $path eq '/soap/tax';
  return carrier_graphql($env) if $path eq '/graphql';
  return_order($1) if $path =~ m{\A/returns/(\d+)\z};
  # Database transactions
  return warehouse()->transfer(3, 4, 1)
    ? text(200, 'moved')
    : text(400, 'not moved')
    if $path eq '/transfers/1';
  return warehouse()->transfer(3, 99, 1)
    ? text(200, 'moved')
    : text(400, 'not moved')
    if $path eq '/transfers/2';
  return text(200, warehouse()->receive(3, 5) // 'received')
    if $path eq '/deliveries/3';
  return text(200, 'counted ' . warehouse()->stocktake(4))
    if $path eq '/stocktakes/4';
  return text(200, 'recounted ' . warehouse()->recount(3, $2 eq 'hold' ? 3 : 0))
    if $path =~ m{\A/recounts/(3)/(hold|wait)\z};
  # A shipment is tracked by the carrier, an outside host (an alias of this
  # service), which tells the trace headers it got
  return [302, [Location => "http://partner.example.com:5000/tracking/$1"], []]
    if $path =~ m{\A/shipments/(\d+)\z};
  return [
    200,
    ['Content-Type' => 'application/json'],
    [
      encode_json({
        map {
          ($_ => exists $env->{"HTTP_\U$_"} ? JSON::PP::true : JSON::PP::false)
        } qw(sentry_trace baggage),
      }),
    ],
  ] if $path =~ m{\A/tracking/\d+\z};
  return [404, ['Content-Type' => 'text/plain'], ['not found']];
};

builder {
  enable 'SentrySDK', traces_sample_rate => 1;
  $app;
};
