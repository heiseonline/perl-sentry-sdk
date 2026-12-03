use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# End-to-end test against a real Sentry: three Perl services in containers
# (Mojolicious frontend, PSGI backend under Starman, CGI::Application under
# Apache with mod_perl), reading MySQL, Memcached and Redis and calling each
# other over HTTP. Checks through Sentry's API what arrived: transactions,
# spans, the trace across the services, errors and the absence of
# processing errors. Needs docker compose and a Sentry project
# to send to; run it locally:
#
#   SENTRY_E2E_HOST=sentry.example.com \
#   SENTRY_E2E_ORG_PROJECT=my-org/my-project \
#   SENTRY_E2E_AUTH_TOKEN=... \
#   prove -v xt/e2e/e2e.t
#
# The token needs the scopes org:read, project:read and event:read. The DSN
# is read from the project's first client key. E2E_KEEP=1 leaves the
# containers running; E2E_SDK_LIB=/path/to/lib tests another checkout.

use Cwd            qw(abs_path);
use File::Basename qw(dirname);
use HTTP::Tiny;
use JSON::PP;
use List::Util qw(first);
use Test::More;
use Time::HiRes qw(time sleep);

use constant {
  FRONTEND     => 'http://127.0.0.1:' . ($ENV{E2E_FRONTEND_PORT} // 38080),
  WAIT_SENTRY  => 600,    # seconds until the events are searchable (ingest may lag)
  WAIT_HELD    => 30,     # seconds more for events a known gap may hold back
  POLL_SECONDS => 5,
};

my @missing = grep { !$ENV{$_} }
  qw(SENTRY_E2E_HOST SENTRY_E2E_ORG_PROJECT SENTRY_E2E_AUTH_TOKEN);
plan skip_all => "set @missing to run against a real Sentry" if @missing;
plan skip_all => 'docker compose not found or its daemon not running'
  if system('docker compose version >/dev/null 2>&1 && docker info >/dev/null 2>&1') != 0;

my ($org, $project) = $ENV{SENTRY_E2E_ORG_PROJECT} =~ m{\A([^/]+)/([^/]+)\z}
  or BAIL_OUT('SENTRY_E2E_ORG_PROJECT must be <org>/<project>');

# Known gaps of the SDK, each checked here as TODO until its fix lands
use constant {
  TODO_TRACE   => 'incoming sentry-trace and baggage are not continued yet',
  TODO_STATUS  => 'http.response.status_code is sent as a string',
  TODO_HEADERS => 'PSGI and CGI request headers keep their CGI names',
  TODO_HOLD    => 'events of a request that died wait for the next request',
  TODO_CACHE   => 'no integration for Cache::Memcached and Redis yet',
  TODO_MODPERL => 'mod_perl transactions carry the URL http://localhost/',
};
our $TODO;
my $http = HTTP::Tiny->new(timeout => 30, verify_SSL => 1);
my $json = JSON::PP->new->utf8;

# Retries what a busy Sentry answers with now and then
sub api ($path) {
  for my $attempt (1 .. 3) {
    my $response = $http->get("https://$ENV{SENTRY_E2E_HOST}/api/0/$path",
      { headers => { Authorization => "Bearer $ENV{SENTRY_E2E_AUTH_TOKEN}" } });
    return $json->decode($response->{content}) if $response->{success};
    die "GET $path: $response->{status} $response->{reason}\n"
      if $attempt == 3 || ($response->{status} != 429 && $response->{status} < 500);
    sleep 2 * $attempt;
  }
}

my $project_id = api("projects/$org/$project/")->{id};
my $dsn        = api("projects/$org/$project/keys/")->[0]{dsn}{public}
  // BAIL_OUT("$org/$project has no client key");

# Every event of this run carries the tag e2e_run
my $run = sprintf 'e2e-%d-%d', time, $$;
my $dir = abs_path(dirname(__FILE__));
my @compose = (qw(docker compose -p sentry-sdk-e2e -f), "$dir/compose.yaml");

# Not local: compose needs them for "down" in END, too
$ENV{SENTRY_DSN}         = $dsn;
$ENV{SENTRY_RELEASE}     = 'sentry-sdk-e2e';
$ENV{SENTRY_ENVIRONMENT} = 'e2e';
system(@compose, qw(up -d --build --wait --force-recreate)) == 0
  or BAIL_OUT('docker compose up failed');
END {
  my $status = $?;    # the test's exit status, which system() would replace
  if (@compose && !$ENV{E2E_KEEP}) {
    system(@compose, qw(down -v)) == 0 or diag 'docker compose down failed';
  }
  $? = $status;
}

sub request ($path) {
  return $http->get(FRONTEND . $path, { headers => { 'X-E2E-Run' => $run } });
}

is request('/orders/1')->{status}, 200, 'order page';
is request('/checkout')->{status}, 502, 'checkout fails in the backend';
is request('/reports/1')->{status}, 200, 'report page';
is request('/report-crash')->{status}, 502, 'report fails in mod_perl';

# What each request leaves in Sentry, once Sentry has processed it
my @expected = (
  [frontend => 'transaction', '/orders/'],
  [frontend => 'transaction', '/checkout'],
  [backend  => 'transaction', '/prices/'],
  [backend  => 'transaction', '/stock/'],
  [backend  => 'transaction', '/pay'],
  [backend  => 'error',       '/pay'],
  [frontend => 'transaction', '/reports/'],
  [frontend => 'transaction', '/report-crash'],
  [modperl  => 'transaction', '#report'],
  [modperl  => 'transaction', '#crash'],
  [modperl  => 'error',       '#crash'],
  [backend  => 'transaction', '/discounts/'],
);
my %event = wait_for_events();
for my $expected (@expected) {
  my ($service, $type, $path) = $expected->@*;
  local $TODO = held($expected);
  ok $event{"$service $type $path"}, "$service sent the $type of $path";
}

subtest 'Sentry processed every event without errors' => sub {
  is_deeply $event{$_}{errors} // [], [], $_ for sort keys %event;
};

my $order  = $event{'frontend transaction /orders/'};
my $prices = $event{'backend transaction /prices/'};
my $stock  = $event{'backend transaction /stock/'};
my ($lwp)  = spans($order, op => 'http.client', description => 'GET http://backend:5000/prices/1');
my ($mojo) = spans($order, op => 'http.client', description => 'GET http://backend:5000/stock/1');

subtest 'frontend transaction' => sub {
  plan skip_all => 'not in Sentry' if !$order;
  my $trace = $order->{contexts}{trace};
  is $trace->{op},     'http.server', 'op';
  is $trace->{status}, 'ok',          'status';

  my @queries = spans($order, op => 'db');
  # Sentry's API returns SQL reformatted over several lines
  is_deeply [map { $_->{description} =~ s/\s+/ /gr } @queries], [
    'SELECT o.id, o.total, c.name AS customer FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.id = ?',
    'SELECT sku, quantity FROM order_lines WHERE order_id = ? ORDER BY sku',
    'UPDATE orders SET total = total WHERE id = ?',
  ], 'a span per query, with the query as description';
  is_deeply [map { $_->{data}{'db.system'} } @queries], [('mysql') x 3],
    'db.system';

  for my $client (grep {defined} $lwp, $mojo) {
    is $client->{status}, 'ok', "$client->{description}: status";
    local $TODO = TODO_STATUS;
    # Encoded, because is() would take the string "200" for 200
    is $json->encode([$client->{data}{'http.response.status_code'}]), '[200]',
      "$client->{description}: status code as number";
  }
  ok $lwp,  'span of the LWP::UserAgent call';
  ok $mojo, 'span of the Mojo::UserAgent call';

  my ($template) = spans($order, op => 'template.render');
  ok $template, 'span of the template';
};

subtest 'backend transactions continue the trace of the calls' => sub {
  local $TODO = TODO_TRACE;
  for ([$prices, $lwp, 'LWP::UserAgent'], [$stock, $mojo, 'Mojo::UserAgent']) {
    my ($callee, $client, $name) = @$_;
    ok $callee && $client, "$name: call and callee in Sentry" or next;
    my $trace = $callee->{contexts}{trace};
    is $trace->{trace_id}, $order->{contexts}{trace}{trace_id}, "$name: trace id";
    is $trace->{parent_span_id}, $client->{span_id},
      "$name: parent is the span of the call";
  }
};

subtest 'backend transaction' => sub {
  plan skip_all => 'not in Sentry' if !$stock;
  my ($query) = spans($stock, op => 'db');
  ok $query, 'span of the query' or return;
  like $query->{data}{'db.system'}, qr/\A(?:mysql|mariadb)\z/, 'db.system';

  my %headers = map { $_->[0] => $_->[1] } request_headers($stock);
  local $TODO = TODO_HEADERS;
  ok exists $headers{'User-Agent'}, 'header names as sent over HTTP'
    or diag explain [sort keys %headers];
};

subtest 'error in the backend' => sub {
  my $error = $event{'backend error /pay'};
  my $pay   = $event{'backend transaction /pay'};
  plan skip_all => 'not in Sentry' if !$error || !$pay;
  my $exception = (entry($error, 'exception') // {})->{values}[-1];
  is $exception->{value}, 'card declined', 'message';
  is $exception->{mechanism}{handled}, JSON::PP::false, 'unhandled';
  is $error->{contexts}{trace}{trace_id}, $pay->{contexts}{trace}{trace_id},
    'in the trace of its transaction';
  is $error->{contexts}{trace}{span_id}, $pay->{contexts}{trace}{span_id},
    'in the root span of its transaction';
  local $TODO = TODO_TRACE;
  my $checkout = $event{'frontend transaction /checkout'} // {};
  is $error->{contexts}{trace}{trace_id}, $checkout->{contexts}{trace}{trace_id},
    'in the trace of the frontend request';
};

subtest 'mod_perl application' => sub {
  my $page   = $event{'frontend transaction /reports/'};
  my $report = $event{'modperl transaction #report'};
  plan skip_all => 'not in Sentry' if !$page || !$report;
  my $trace = $report->{contexts}{trace};
  is $report->{title}, 'My::Shop::Report#report', 'named after class and run mode';
  is $trace->{op},     'http.server', 'op';
  is $trace->{status}, 'ok',          'status';

  my ($query) = spans($report, op => 'db');
  is $query && $query->{description} =~ s/\s+/ /gr,
    'SELECT SUM(quantity) FROM order_lines WHERE order_id = ?', 'span of the query';

  {
    local $TODO = TODO_TRACE;
    my ($call) = spans($page, op => 'http.client');
    is $trace->{trace_id}, $page->{contexts}{trace}{trace_id}, 'trace of the frontend';
    is $trace->{parent_span_id}, $call && $call->{span_id},
      'parent is the frontend\'s span of the call';

    my ($discounts) = spans($report, op => 'http.client');
    my $callee = $event{'backend transaction /discounts/'} // {};
    is $callee->{contexts}{trace}{parent_span_id}, $discounts && $discounts->{span_id},
      'its call continues in the backend';
  }
  {
    local $TODO = TODO_CACHE;
    ok scalar(spans($report, op => 'cache.get')), 'span of the Memcached get';
    ok scalar(spans($report, op => 'db.redis')),  'span of the Redis command';
  }
  {
    local $TODO = TODO_MODPERL;
    is((entry($report, 'request') // {})->{url},
      'http://modperl:8080/registry/report.pl', 'URL of the request');
  }
};

subtest 'error in mod_perl' => sub {
  my $error = $event{'modperl error #crash'};
  my $crash = $event{'modperl transaction #crash'};
  plan skip_all => 'not in Sentry' if !$error || !$crash;
  my $exception = (entry($error, 'exception') // {})->{values}[-1];
  is $exception->{value}, 'report generator failed', 'message';
  is $exception->{mechanism}{handled}, JSON::PP::false, 'unhandled';
  is $error->{contexts}{trace}{span_id}, $crash->{contexts}{trace}{span_id},
    'in the root span of its transaction';
  local $TODO = TODO_TRACE;
  my $page = $event{'frontend transaction /report-crash'} // {};
  is $error->{contexts}{trace}{trace_id}, $page->{contexts}{trace}{trace_id},
    'in the trace of the frontend request';
};

done_testing;

# The TODO reason if a known gap holds $expected back
sub held ($expected) {
  return $expected->[2] eq '/pay' ? TODO_HOLD : undef;
}

# The full events of @expected found until WAIT_SENTRY, by "service type
# path". Held events get WAIT_HELD more once all others are there.
sub wait_for_events () {
  my $deadline = time + WAIT_SENTRY;
  my $required = grep { !held($_) } @expected;
  my $query    = join '&', "project=$project_id", 'statsPeriod=1h',
    'per_page=100', "query=e2e_run:$run",
    map {"field=$_"} qw(id event.type transaction server_name);
  my %found;
  while (1) {
    for my $row (api("organizations/$org/events/?$query")->{data}->@*) {
      for my $expected (@expected) {
        my ($service, $type, $path) = $expected->@*;
        next if $row->{'event.type'} ne $type
          || ($row->{server_name} // '') ne $service
          || index($row->{transaction} // '', $path) < 0;
        $found{"$service $type $path"} //= $row->{id};
      }
    }
    last if keys %found == @expected || time > $deadline;
    my $found_required = grep { !held($_) && $found{ join ' ', $_->@* } } @expected;
    $deadline = time + WAIT_HELD
      if $found_required == $required && $deadline > time + WAIT_HELD;
    sleep POLL_SECONDS;
  }
  return map { ($_ => api("projects/$org/$project/events/$found{$_}/")) }
    keys %found;
}

sub entry ($event, $type) {
  return undef if !$event;
  my $entry = first { $_->{type} eq $type } $event->{entries}->@*;
  return $entry && $entry->{data};
}

sub spans ($event, %match) {
  return grep {
    my $span = $_;
    !grep { ($span->{$_} // '') ne $match{$_} } keys %match
  } (entry($event, 'spans') // [])->@*;
}

sub request_headers ($event) {
  return ((entry($event, 'request') // {})->{headers} // [])->@*;
}
