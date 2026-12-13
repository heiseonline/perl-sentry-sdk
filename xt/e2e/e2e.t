use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# End-to-end test against a real Sentry: Perl services in containers behind
# nginx (Mojolicious under prefork and under hypnotoad, which the test
# deploys again, CGI::Application under FastCGI with a process per unix
# socket), a PSGI backend under Starman and CGI::Application
# under Apache with mod_perl, reading MySQL, Memcached and Redis and calling
# each other over HTTP. Checks through Sentry's API what arrived: root spans,
# spans, the trace across the services, errors and the absence of
# processing errors, logs, metrics, feedback and attachments. Needs docker compose and a Sentry project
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
# Runs at the same time need their own E2E_COMPOSE_PROJECT and
# E2E_FRONTEND_PORT; the tag e2e_run keeps their events apart in Sentry.
#
# The check-ins of the cron jobs create the monitors stock-sync and
# order-summary in the project, with schedules that never come due. The
# token cannot delete them: remove them in Sentry after the last run.

use Cwd qw(abs_path);
use File::Basename qw(dirname);
use HTTP::Tiny;
use JSON::PP;
use List::Util qw(any first sum0);
use POSIX ();
use Test::More;
use Time::HiRes qw(time sleep);
use Time::Local ();

use constant {
  FRONTEND => 'http://127.0.0.1:' . ($ENV{E2E_FRONTEND_PORT} // 38080),
  WAIT_SENTRY => 600, # seconds until the events are searchable (ingest may lag)
  POLL_SECONDS => 5,
  CALL_OVERHEAD => 0.04, # seconds a call may take beyond its callee (a send: ~0.1)
  # Seconds until Sentry received what a request ended with: logs and
  # metrics wait up to batch_flush_interval (5 s) for others to share an
  # envelope with
  SENT_WITHIN => 8,
  IDLE_CONNECTION => 30, # seconds a connection to Sentry is kept unused
  EXTENDED => !!$ENV{E2E_EXTENDED}, # backends beyond the common stack
};
# The services that send to Sentry
use constant SENDERS => (
  qw(frontend hypnotoad account backend modperl cgi),
  EXTENDED ? 'twiggy' : (),
);
# When Sentry received a log, when it was logged (nanoseconds)
use constant LOG_TIMESTAMPS => qw(observed_timestamp timestamp_precise);

my @missing = grep { !$ENV{$_} } qw(
  SENTRY_E2E_HOST SENTRY_E2E_ORG_PROJECT SENTRY_E2E_AUTH_TOKEN
);
plan skip_all => "set @missing to run against a real Sentry" if @missing;
plan skip_all => 'docker compose not found or its daemon not running'
  if system(
    'docker compose version >/dev/null 2>&1 && docker info >/dev/null 2>&1',
  ) != 0;

my ($org, $project) = $ENV{SENTRY_E2E_ORG_PROJECT} =~ m{\A([^/]+)/([^/]+)\z} or
  BAIL_OUT('SENTRY_E2E_ORG_PROJECT must be <org>/<project>');

my $http = HTTP::Tiny->new(timeout => 30, verify_SSL => 1);
my $no_redirects = HTTP::Tiny->new(timeout => 30, max_redirect => 0);
my $json = JSON::PP->new->utf8;

sub api($path) {
  return $json->decode(api_response($path)->{content});
}

# The rows of every page of a listing, which Sentry links by cursor
sub api_rows($path) {
  my (@rows, $cursor);
  while (1) {
    my $response = api_response(
      $path . (defined $cursor ? "&cursor=$cursor" : ''),
    );
    push @rows, $json->decode($response->{content})->{data}->@*;
    ($cursor) =
      ($response->{headers}{link} // '') =~
      /rel="next"; results="true"; cursor="([^"]+)"/ or return @rows;
  }
}

# Retries what a busy Sentry answers with now and then
sub api_response($path) {
  for my $attempt (1 .. 3) {
    my $response = $http->get("https://$ENV{SENTRY_E2E_HOST}/api/0/$path", {
      headers => { Authorization => "Bearer $ENV{SENTRY_E2E_AUTH_TOKEN}" },
    });
    return $response if $response->{success};
    die "GET $path: $response->{status} $response->{reason}\n"
      if $attempt == 3 ||
        ($response->{status} != 429 && $response->{status} < 500);
    sleep 2 * $attempt;
  }
}

my $project_id = api("projects/$org/$project/")->{id};
my $dsn =
  api("projects/$org/$project/keys/")->[0]{dsn}{public} //
  BAIL_OUT("$org/$project has no client key");

# Every event of this run carries the tag e2e_run, every root span the
# attribute: root spans no longer get the scope's tags
my $run_started = time;
my $run = sprintf 'e2e-%d-%d', $run_started, $$;
my $dir = abs_path(dirname(__FILE__));
my @compose = (
  qw(docker compose -p),
  $ENV{E2E_COMPOSE_PROJECT} // q{sentry-sdk-e2e},
  q{-f},
  "$dir/compose.yaml",
  EXTENDED ? qw(--profile extended) : (),
);

# Not local: compose needs them for "down" in END, too
$ENV{SENTRY_DSN} = $dsn;
# The DSN through the rate-limiting proxy, the scenario in its path
sub proxy_dsn($scenario) {
  $dsn =~ s{\Ahttps?://([^@/]+)\@[^/]+/}{http://$1\@proxy:9100/$scenario/}r;
}
$ENV{E2E_THROTTLED_DSN} = proxy_dsn('worker');
# Its own release: Sentry counts the sessions of a run by it
$ENV{SENTRY_RELEASE} = "sentry-sdk-e2e-$run";
$ENV{SENTRY_ENVIRONMENT} = 'e2e';
system(@compose, qw(up -d --build --wait --force-recreate)) == 0 or
  BAIL_OUT('docker compose up failed');
END {
  my $status = $?; # the test's exit status, which system() would replace

  # What the SDK warned about in the services, e.g. why it could not send
  if (@compose && !Test::More->builder->is_passing) {
    my @warnings = grep {
      /\[Sentry[^\]]*\] (?:WARNING|ERROR)/
    } qx{@compose logs --no-color 2>&1};
    diag "SDK warnings of the services:\n", @warnings ? @warnings : "none\n";
  }
  if (@compose && !$ENV{E2E_KEEP}) {
    system(@compose, qw(down -v)) == 0 or diag 'docker compose down failed';
  }
  $? = $status;
}

sub request($path, $client = $http) {
  return $client->get(FRONTEND . $path, { headers => { 'X-E2E-Run' => $run } });
}

is request('/orders/1')->{status}, 200, 'order page';
is request('/account/?rm=profile&id=1')->{status}, 200, 'profile page';
is request('/account/?rm=redeem&code=SPRING')->{status},
  500,
  'voucher fails in the frontend';
is request('/account/?rm=recycle')->{status},
  200,
  'run mode that ends its FastCGI process';
is request('/account/?rm=catalog&id=1')->{status}, 200, 'catalog';
is request('/account/?rm=catalog&id=2')->{status}, 500, 'catalog fails';
is request('/account/?rm=invoice&id=1')->{status}, 500, 'broken template';
is request('/account/?rm=nonsense')->{status}, 404, 'unknown run mode';
is request('/account/?rm=history&id=1', $no_redirects)->{status},
  301,
  'former address redirects';
is request('/account/?rm=order&id=99')->{status}, 404, 'unknown order';
is request('/registry/summary.pl?rm=crash')->{status},
  500,
  'another script fails the same way';
is request('/previous/registry/report.pl?rm=crash')->{status},
  500,
  'the same script fails in another directory';
is request('/coupons/SPRING')->{status}, 500, 'template fails';
hot_deployment();
is request('/hot/loyalty/1')->{status}, 200, 'served after the hot deployment';
is request('/checkout')->{status}, 502, 'checkout fails in the backend';
is request('/reports/1')->{status}, 200, 'report page';
is request('/report-crash')->{status}, 502, 'report fails in mod_perl';
is request('/cart/1')->{status}, 200, 'cart';
is request('/payments/2')->{status}, 500, 'payment fails';
is request('/offers/6')->{status}, 500, 'offer behind feature flags fails';
is request('/parcels/7')->{status}, 500, 'parcel the carrier knows nothing of';
my $export = request('/account/?rm=export');
is_deeply [$export->{status}, substr($export->{content}, 0, 4)],
  [200, "PK\x03\x04"],
  'export as ZIP archive';
my $stock_report = request('/stock-report');
is $stock_report->{status}, 200, 'stock report';
is request('/labels/3')->{content},
  "SHIP order 3\n",
  'label from a program run with backticks';
my $support = request('/account/?rm=feedback&id=1');
is $support->{status}, 200, 'support form';
my $support_ids = eval { $json->decode($support->{content}) } // {};

# Plain CGI: what the client receives must not depend on the SDK
my %cgi_status = (
  'hello.pl' => 200,
  'missing.pl' => 404,
  'crash.pl' => 500,
  'late.pl' => 200,
  'download.pl' => 200,
);
for my $script (sort keys %cgi_status) {
  my $with = request("/cgi-bin/$script");
  my $without = request("/plain-cgi-bin/$script");
  is $with->{status}, $cgi_status{$script}, "CGI $script: status";
  is_deeply [@$with{qw(status content)}, $with->{headers}{'content-type'}],
    [@$without{qw(status content)}, $without->{headers}{'content-type'}],
    "CGI $script: the same response as without the SDK";
}
is request('/cgi-bin/shop.pl')->{status}, 200, 'CGI::Application as CGI script';
is request('/cgi-bin/catalog.pl/storefront/front')->{status},
  200,
  'CGI::Application::Dispatch';
is request('/cgi-bin/catalog.pl/storefront/nope')->{status},
  404,
  'Dispatch: unknown run mode';

# With the profile "extended": the integrations beyond the common stack
if (EXTENDED) {
  is request('/search/books')->{status}, 200, 'search';
  is request('/reviews/9')->{status}, 500, 'reviews of a product without any';
  my $thumbnail = request('/thumbnails/1');
  is $thumbnail->{status}, 200, 'thumbnail';
  is $thumbnail->{headers}{'x-stock'},
    '1,2,3 on Linux',
    'thumbnail: output of the programs';
  is request('/account/?rm=statement&id=1')->{status}, 200, 'statement';
  is request('/account/?rm=staff&uid=jane')->{status}, 200, 'staff';
  is request('/account/?rm=quote&id=1')->{status}, 200, 'quote';
  is request('/invoices/2')->{status}, 200, 'invoice in S3-compatible storage';
  my $avatar = request('/account/?rm=avatar&id=1');
  is_deeply
    [
      $avatar->@{qw(status)},
      $avatar->{headers}{'content-type'},
      substr($avatar->{content}, 0, 4),
    ],
    [200, 'image/png', "\x89PNG"],
    'avatar with Graphics::Magick';
  is request('/mirrors/2')->{status}, 500, 'mirror refused by the storage';
  is request('/account/?rm=login&uid=jane&password=e2e-secret-wrong')->{status},
    401,
    'login with a wrong password';
  isnt
    system(
      @compose,
      qw(exec -T -e),
      "E2E_RUN=$run",
      qw(-e SENTRY_SEND_DEFAULT_PII=1),
      qw(account perl cron/staff-sync.pl),
    ),
    0,
    'directory job with expired credentials';
  is
    system(
      @compose,
      qw(exec -T twiggy perl -MAnyEvent -MAnyEvent::HTTP -e),
      <<'PERL',
my ($cv, @failed) = (AE::cv);
for my $n (1 .. 4) {
  $cv->begin;
  http_get "http://127.0.0.1:5001/waits/$n", headers => { 'X-E2E-Run' => $ARGV[0] }, sub {
    push @failed, $n if $_[1]{Status} != 200;
    $cv->end;
  };
}
$cv->recv;
exit !!@failed;
PERL
      $run,
    ),
    0,
    'Twiggy: requests at the same time';

  # Backpressure: jobs and a worker sending bursts through the proxy, which
  # refuses the first envelope of each with a rate limit (under a release
  # of their own, apart from the run's sessions)
  my @jobs = map {
    open my $job,
      '-|',
      @compose,
      qw(exec -T -e),
      "SENTRY_DSN=${\ proxy_dsn($_)}",
      '-e',
      "SENTRY_RELEASE=$ENV{SENTRY_RELEASE}-backpressure",
      qw(account perl cron/burst.pl) or die "burst: $!\n";
    $job;
  } qw(job logs);
  is
    system(
      @compose,
      qw(exec -T throttled perl -MHTTP::Tiny -MTime::HiRes=time,sleep -e),
      <<'PERL',
my $http    = HTTP::Tiny->new;
my $started = time;
my @failed;
my $burst = sub { push @failed, grep { !$http->get('http://127.0.0.1:5002/')->{success} } 1 .. shift };
$burst->(1);
sleep $started + 10.5 - time;
$burst->(40);
sleep $started + 13 - time;
$burst->(20);
exit !!@failed;
PERL
    ),
    0,
    'worker: bursts of requests';
  ok close($_), 'job: bursts of root spans' for @jobs;
  is system(@compose, qw(stop -t 30 throttled)), 0, 'worker stopped';
}
my @backpressure = EXTENDED
  ? map { $json->decode($_) }
    grep { /\S/ }
    split /\n/,
      qx{@compose exec -T proxy perl -MHTTP::Tiny -e 'print HTTP::Tiny->new->get(q{http://127.0.0.1:9100/log})->{content}'}
  : ();
if (EXTENDED) {
  is
    system(@compose, qw(exec -T -e), "E2E_RUN=$run", qw(
      account perl cron/order-summary.pl
    )),
    0,
    'nightly job';
}

# A partner system calls the backend directly, with its credentials
is system(@compose, qw(exec -T backend perl -MHTTP::Tiny -e), <<'PERL', $run),
my $response = HTTP::Tiny->new->post('http://127.0.0.1:5000/refunds', { headers => {
  'X-E2E-Run' => $ARGV[0], Authorization => 'Bearer e2e-secret-token',
  Cookie => 'session=e2e-secret-cookie', 'X-Api-Key' => 'e2e-secret-key',
} });
exit($response->{status} == 500 ? 0 : 1);
PERL
  0,
  'direct call';
is system(@compose, qw(exec -T backend perl -MHTTP::Tiny -e), <<'PERL', $run),
my $response = HTTP::Tiny->new->post('http://127.0.0.1:5000/returns/5', { headers => { 'X-E2E-Run' => $ARGV[0] } });
exit($response->{status} == 500 ? 0 : 1);
PERL
  0,
  'return fails';

# Database transactions in the backend; two recounts at the same time, the
# second waiting for the first's lock on the row
is system(@compose, qw(exec -T backend perl -MHTTP::Tiny -e), <<'PERL', $run),
# No keep-alive: Starman closes an idle connection after one second, the very
# time the wait below comes, and HTTP::Tiny retries no reset connection
my $http = HTTP::Tiny->new(timeout => 10, keep_alive => 0, default_headers => { 'X-E2E-Run' => $ARGV[0] });
my %expected = ('/transfers/1' => 200, '/transfers/2' => 400, '/deliveries/3' => 200, '/stocktakes/4' => 200);
sub get { $http->get("http://127.0.0.1:5000$_[0]") }
sub failure { my ($path, $response) = @_; "$path: $response->{status} $response->{content}" }
my @failed = map { my $r = get($_); $r->{status} == $expected{$_} ? () : failure($_, $r) } sort keys %expected;
my $pid = fork // die "fork: $!\n";
if (!$pid) {
  my $response = get('/recounts/3/hold');
  print STDERR failure('/recounts/3/hold', $response), "\n" if !$response->{success};
  exit !$response->{success};
}
# Time for the first to lock the row, which it holds for three seconds
select undef, undef, undef, 1;
my $wait = get('/recounts/3/wait');
push @failed, failure('/recounts/3/wait', $wait) if !$wait->{success};
waitpid $pid, 0;
push @failed, 'hold (see above)' if $?;
print STDERR map {"failed: $_\n"} @failed;
exit !!@failed;
PERL
  0,
  'database transactions';

# Connections of the processes to Sentry while requests come, and once
# they have stopped for longer than a kept connection may idle
my %connections_busy = sentry_connections();
my $idle_since = time;

# A job that fails, then every service stopped as its init system would:
# gracefully, so that it sends the sessions it still holds
isnt
  system(@compose, qw(exec -T -e), "E2E_RUN=$run", qw(
    account perl cron/stock-sync.pl
  )),
  0,
  'failing job';
my $tracking = do {
  open my $output, '-|', @compose, qw(exec -T -e), "E2E_RUN=$run", qw(
    account perl cron/shipment-sync.pl
  ) or die "shipment-sync: $!\n";
  local $/;
  <$output>;
};
is
  system(@compose, qw(exec -T -e), "E2E_RUN=$run", qw(
    account perl cron/stock-alert.pl
  )),
  0,
  'stock alert';
# Its output, the die message only
my $price_export = do {
  open my $output,
    '-|',
    'sh',
    '-c',
    'exec "$@" 2>&1',
    'sh',
    @compose,
    qw(exec -T -e),
    "E2E_RUN=$run",
    qw(account perl cron/price-export.pl) or die "price-export: $!\n";
  local $/;
  <$output>;
};
sleep $idle_since + IDLE_CONNECTION + 5 - time
  if $idle_since + IDLE_CONNECTION + 5 > time;
my %connections_idle = sentry_connections();
stop_hypnotoad();
is system(@compose, qw(stop -t 30), SENDERS), 0, 'services stopped';

# What each request leaves in Sentry, once Sentry has processed it
my @expected = (
  [frontend => 'transaction', '/orders/'],
  [account => 'transaction', '#customer'],
  [frontend => 'transaction', '/loyalty/'],
  [account => 'transaction', '#profile'],
  [frontend => 'transaction', '/recommendations/'],
  [account => 'transaction', '#redeem'],
  [account => 'error', '#redeem'],
  [account => 'client_error', '#redeem'],
  [frontend => 'transaction', '/vouchers/'],
  [frontend => 'error', '/vouchers/'],
  [account => 'transaction', '#recycle'],
  [account => 'transaction', '#invoice'],
  [account => 'error', '#invoice'],
  [account => 'transaction', '#AUTOLOAD'],
  [account => 'transaction', '#history'],
  [account => 'transaction', '#order'],
  [modperl => 'error', '/registry/summary.pl'],
  [modperl => 'error', '/previous/registry/report.pl'],
  [account => 'transaction', 'Books'],
  [account => 'transaction', 'Music'],
  [account => 'error', 'Music'],
  [frontend => 'transaction', '/coupons/'],
  [frontend => 'error', '/coupons/'],
  [hypnotoad => 'transaction', '/slow'],
  [hypnotoad => 'transaction', '/loyalty/'],
  [frontend => 'transaction', '/checkout'],
  [frontend => 'client_error', '/checkout'],
  [backend => 'transaction', '/prices/1'],
  [backend => 'transaction', '/stock/'],
  [backend => 'transaction', '/pay'],
  [backend => 'error', '/pay'],
  [backend => 'transaction', '/refunds'],
  [backend => 'error', '/refunds'],
  [frontend => 'transaction', '/reports/'],
  [frontend => 'transaction', '/report-crash'],
  [frontend => 'client_error', '/report-crash'],
  [modperl => 'transaction', '#report'],
  [modperl => 'transaction', '#crash http://modperl:8080/'],
  [modperl => 'error', '#crash http://modperl:8080/'],
  [backend => 'transaction', '/discounts/1'],
  [frontend => 'transaction', '/payments/'],
  [frontend => 'error', '/payments/'],
  [backend => 'transaction', '/discounts/2'],
  [account => 'error', 'stock-sync'],
  [account => 'error', 'price-export'],
  [backend => 'transaction', '/returns/5'],
  [backend => 'error', '/returns/5'],
  [account => 'error', 'stock-alert'],
  [frontend => 'transaction', '/labels/'],
  [frontend => 'transaction', '/offers/'],
  [frontend => 'transaction', '/stock-report'],
  [frontend => 'transaction', '/parcels/'],
  [account => 'transaction', '#export'],
  [frontend => 'error', '/parcels/'],
  [frontend => 'client_error', '/parcels/'],
  [backend => 'transaction', '/graphql'],
  (
    map { [backend => 'transaction', $_] } qw(
      /transfers/1 /transfers/2 /deliveries/3 /stocktakes/4 /recounts/3/hold
      /recounts/3/wait
    )
  ),
  [frontend => 'error', '/offers/'],
  [frontend => 'transaction', 'shipping-label'],
  [account => 'transaction', 'shipment-sync'],
  [backend => 'transaction', '/shipments/4'],
  [backend => 'transaction', '/tracking/4'],
  [frontend => 'transaction', '/cart/'],
  [account => 'transaction', '#feedback'],
  [account => 'error', '#feedback'],
  [cgi => 'transaction', '/cgi-bin/hello.pl'],
  [cgi => 'transaction', '/cgi-bin/missing.pl'],
  [cgi => 'transaction', '/cgi-bin/crash.pl'],
  [cgi => 'error', '/cgi-bin/crash.pl'],
  [cgi => 'transaction', '/cgi-bin/late.pl'],
  [cgi => 'error', '/cgi-bin/late.pl'],
  [cgi => 'transaction', '/cgi-bin/download.pl'],
  [cgi => 'transaction', '#front'],
  [cgi => 'transaction', 'GET /storefront/front'],
  [cgi => 'transaction', 'GET /:app/:rm'],
);
my @expected_extended = (
  [frontend => 'transaction', '/search/'],
  [frontend => 'transaction', '/reviews/'],
  [frontend => 'error', '/reviews/'],
  [backend => 'transaction', '/prices/2'],
  [frontend => 'transaction', '/thumbnails/'],
  [account => 'transaction', '#statement'],
  [account => 'transaction', '#staff'],
  [account => 'transaction', '#quote'],
  [frontend => 'transaction', '/invoices/'],
  [account => 'transaction', '#avatar'],
  [frontend => 'transaction', '/mirrors/'],
  [frontend => 'error', '/mirrors/'],
  [backend => 'transaction', '/soap/tax'],
  [account => 'transaction', 'order-summary'],
  [account => 'transaction', '#login'],
  [account => 'transaction', 'staff-sync'],
  (
    map {
      (
        [twiggy => 'transaction', "/waits/$_"],
        [backend => 'transaction', "/reservations/$_"],
      )
    } 1 .. 4
  ),
  [twiggy => 'error', '/waits/3'],
);
push @expected, @expected_extended if EXTENDED;
my %count; # events per "service type path" and per "service type"
my %session_errors; # the sessions with errors (see session_of)
my %event = wait_for_events();
for my $expected (@expected) {
  my ($service, $type, $path) = $expected->@*;
  ok $event{"$service $type $path"}, "$service sent the $type of $path";
}
diag_discards() if grep { !$event{"$_->[0] $_->[1] $_->[2]"} } @expected;

subtest 'Sentry processed every event without errors' => sub {
  is_deeply $event{$_}{errors} // [], [], $_ for sort keys %event;
};

my $order = $event{'frontend transaction /orders/'};
my $prices = $event{'backend transaction /prices/1'};
my $stock = $event{'backend transaction /stock/'};
my ($lwp) = spans(
  $order,
  op => 'http.client',
  description => 'GET http://backend:5000/prices/1',
);
my ($mojo) = spans(
  $order,
  op => 'http.client',
  description => 'GET http://backend:5000/stock/1',
);

subtest 'integrations beyond the common stack' => sub {
  plan skip_all => 'set E2E_EXTENDED=1 to run them' if !EXTENDED;
  my @events = map { $event{$_} // () }
    map { "$_->[0] $_->[1] $_->[2]" }
    @expected_extended;
  plan skip_all => 'not in Sentry' if @events != @expected_extended;

  my @statement = queries($event{'account transaction #statement'});
  is_deeply [map { $_->{data}{'db.collection.name'} // '' } @statement],
    [qw(customers orders)],
    'DBIx::Class: a span per query, with the table of its result source';

  my $search = $event{'frontend transaction /search/'};
  my ($missing) = spans($search, op => 'db', description => 'HEAD /products');
  is $missing && $missing->{status},
    'error',
    'Elasticsearch: status of a missing index';
  my @documents = grep {
    ($_->{data}{'db.system.name'} // '') eq 'mongodb'
  } spans($search, op => 'db');
  ok(
    (grep { ($_->{data}{'db.collection.name'} // '') eq 'reviews' } @documents),
    'MongoDB: spans of the collection',
  );
  # Sentry shows breadcrumbs of category query as SQL, reformatted
  my $review = $event{'frontend error /reviews/'};
  my $mongodb = sub {
    grep { ($_->{data}{'db.system.name'} // '') eq 'mongodb' } @_;
  };
  my @sent = $review
    ? $mongodb->(
      (api(
        "projects/$org/$project/events/$review->{id}/json/",
      )->{breadcrumbs}{values} // [])->@*,
    )
    : ();
  my @shown = $review
    ? $mongodb->(((entry($review, 'breadcrumbs') // {})->{values} // [])->@*)
    : ();
  ok @sent, 'MongoDB: breadcrumbs of the error';
  is_deeply [map { [$_->@{qw(type category message messageFormat)}] } @shown],
    [map { ['query', 'mongodb', $_->{message}, undef] } @sent],
    'MongoDB: breadcrumbs of category mongodb, shown as sent';
  my ($people) = grep { $_->{description} =~ /\Asearch / } spans(
    $event{'account transaction #staff'},
    op => 'db.ldap',
  );
  is $people && $people->{data}{'db.response.returned_rows'},
    1,
    'LDAP: rows of a search';

  my ($tiny) = spans(
    $search,
    op => 'http.client',
    description => 'GET http://backend:5000/prices/2',
  );
  is $event{'backend transaction /prices/2'}{contexts}{trace}{parent_span_id},
    $tiny && $tiny->{span_id},
    'HTTP::Tiny: the call continues in the backend';

  my $quote = $event{'account transaction #quote'};
  my ($call) = spans($quote, op => 'http.client');
  is $event{'backend transaction /soap/tax'}{contexts}{trace}{parent_span_id},
    $call && $call->{span_id},
    'SOAP::Lite: the call continues in the backend';

  # Each integration names itself as origin of its spans
  my %origins;
  $origins{$_->{origin} // ''} = 1
    for map { (entry($_, 'spans') // [])->@* } @events;
  ok $origins{$_}, "spans with origin $_"
    for qw(
      auto.http.http_tiny auto.image.image_magick auto.subprocess.ipc_open3
      auto.subprocess.ipc_cmd auto.template.html_template auto.template.libxslt
      auto.file.net_ftp auto.smtp.net_smtp auto.mail.mime_lite
      auto.rpc.soap_lite auto.db.dbix_class auto.db.elasticsearch
      auto.db.mongodb auto.db.ldap auto.subprocess.readpipe
      auto.object.net_amazon_s3 auto.image.graphics_magick
    );
};

# A session per request, none of the processes that serve them, and one per
# run of a job; those with an error (see is_session_error) errored or
# crashed. Sentry counts unhandled sessions among the errored ones too
# (errored: all with errors but crashed and abnormal), so they are a part
# of them, not a status of their own in the sum.
subtest 'release health' => sub {
  # The jobs that send no root span: the failing ones and the stock alert
  my %expected = (total => 3, unhealthy => scalar keys %session_errors);
  for my $key (keys %count) {
    my ($type) = $key =~ /\A\S+ (\S+)\z/ or next;
    $expected{total} += $count{$key} if $type eq 'transaction';
  }
  my %status;
  my $deadline = time + WAIT_SENTRY;
  while (1) {
    %status = sessions($ENV{SENTRY_RELEASE});
    last
      if sum0(@status{qw(healthy errored crashed abnormal)}) >=
        $expected{total} || time > $deadline;
    sleep POLL_SECONDS;
  }
  is sum0(@status{qw(healthy errored crashed abnormal)}),
    $expected{total},
    'one session per root span of a request or job' or diag explain \%status;
  is $status{errored} + $status{crashed},
    $expected{unhealthy},
    'errored or crashed: one per session with an error event' or
    diag explain \%status;
  # Requests that died while their process went on: the events of
  # unhandled errors but those of a process dying of one, whose session
  # crashed (one event each; every error event has its session, see above)
  my $unhandled =
    () = api_rows(
      "organizations/$org/events/?" .
        $http->www_form_urlencode({
          project => $project_id,
          statsPeriod => '1h',
          per_page => 100,
          field => 'id',
          query => "e2e_run:$run release:$ENV{SENTRY_RELEASE} event.type:error error.unhandled:true",
        }),
    );
  is $status{unhandled},
    $unhandled - $status{crashed},
    'unhandled: one per unhandled error its process survived' or
    diag explain \%status;
  ok $status{unhandled} <= $status{errored}, 'unhandled: some of the errored' or
    diag explain \%status;
  is $status{abnormal}, 0, 'none abnormal';

  my %control = sessions("$ENV{SENTRY_RELEASE}-control");
  is sum0(@control{qw(healthy errored unhandled crashed abnormal)}),
    0,
    'none from hypnotoad controlling the server';
};

# Check-ins of the jobs, the monitor created from their configuration
subtest 'cron monitors' => sub {
  my %expected = (
    'stock-sync' => 'error',
    EXTENDED ? ('order-summary' => 'ok') : (),
  );
  # Sentry processes check-ins apart from events, so they may come later
  my $deadline = time + WAIT_SENTRY;
  for my $slug (sort keys %expected) {
    my $check_in;
    while (1) {
      # No tag of the run on check-ins: every one since its start is its own
      ($check_in) = grep {
        ($_->{environment} // '') eq $ENV{SENTRY_ENVIRONMENT} &&
          iso_time($_->{dateCreated}) >= $run_started
      } (eval { api("organizations/$org/monitors/$slug/checkins/") } // [])->@*;
      last
        if ($check_in && $check_in->{status} ne 'in_progress') ||
          time > $deadline;
      sleep POLL_SECONDS;
    }
    is $check_in && $check_in->{status},
      $expected{$slug},
      "$slug: status of its check-in";
    ok $check_in && $check_in->{duration}, "$slug: with its duration";
  }
};

subtest 'plain CGI' => sub {
  my %status = (
    'hello.pl' => 'ok',
    'missing.pl' => 'error',
    'crash.pl' => 'error',
    'late.pl' => 'error',
    'download.pl' => 'ok',
  );
  for my $script (sort keys %status) {
    my $transaction = $event{"cgi transaction /cgi-bin/$script"} or next;
    is $transaction->{contexts}{trace}{status},
      $status{$script},
      "$script: status";
    is $count{"cgi transaction /cgi-bin/$script"},
      1,
      "$script: one transaction";
    is(
      (entry($transaction, 'request') // {})->{url},
      stored_url(FRONTEND . "/cgi-bin/$script"),
      "$script: URL of the request",
    );
  }
  my $crash = $event{'cgi error /cgi-bin/crash.pl'};
  is $crash && tag($crash, 'handled'), 'no', 'crash.pl: unhandled';
};

subtest 'logs and metrics of a request' => sub {
  my $cart = $event{'frontend transaction /cart/'} or
    return fail 'no cart transaction';
  my $trace = $cart->{contexts}{trace}{trace_id};
  my @logs = explore(
    logs => "trace:$trace",
    2,
    'message',
    'severity',
    'logger.name',
    'sentry.origin',
    'tags[cart.value,number]',
    LOG_TIMESTAMPS,
  );
  is_deeply
    [
      map { without_timestamps($_) }
        sort { $a->{message} cmp $b->{message} }
        @logs,
    ],
    [
      {
        message => 'Cart 1 checked out',
        severity => 'info',
        'logger.name' => 'main',
        'sentry.origin' => 'auto.log.mojo_log',
        'tags[cart.value,number]' => undef,
      },
      {
        message => 'Cart 1 has 3 items',
        severity => 'info',
        'logger.name' => undef,
        'sentry.origin' => undef,
        'tags[cart.value,number]' => 59.97,
      },
    ],
    'Mojo::Log and the logger of the SDK';
  ok !grep({ !sent_within($_) } @logs), 'sent when the request ended' or
    diag explain \@logs;

  is_deeply
    [
      sort { $a->{'metric.name'} cmp $b->{'metric.name'} } explore(
        tracemetrics => "trace:$trace",
        2,
        qw(metric.name metric.type value),
      ),
    ],
    [
      {
        'metric.name' => 'cart.checkout',
        'metric.type' => 'counter',
        value => 1,
      },
      {
        'metric.name' => 'cart.value',
        'metric.type' => 'distribution',
        value => 59.97,
      },
    ],
    'metrics';

  my $order_trace = $order->{contexts}{trace}{trace_id} or
    return fail 'no order transaction';
  is_deeply
    [
      sort {
        $a->{'tags[table,string]'} cmp $b->{'tags[table,string]'}
      } explore(
        tracemetrics => "trace:$order_trace metric.name:order.lines",
        2,
        'metric.name',
        'metric.type',
        'tags[table,string]',
      ),
    ],
    [
      {
        'metric.name' => 'order.lines',
        'metric.type' => 'gauge',
        'tags[table,string]' => 'prices',
      },
      {
        'metric.name' => 'order.lines',
        'metric.type' => 'gauge',
        'tags[table,string]' => 'stock',
      },
    ],
    'metrics of the PSGI backend';
};

subtest 'feedback on an error, with attachments' => sub {
  my $error = $event{'account error #feedback'} or
    return fail 'no error of the support form';
  is $error->{id},
    $support_ids->{event},
    'error of the id capture_exception returned';
  is_deeply [attachments($error->{id}, 1)],
    [['order.json', 'application/json']],
    'error with the attachment of the scope';

  my $feedback = feedback_event() or return fail "no feedback of $run";
  is $feedback->{id},
    $support_ids->{feedback},
    'feedback of the id capture_feedback returned';
  is_deeply $feedback->{contexts}{feedback},
    {
      message => 'I was charged twice for order 1',
      name => 'Jane Doe',
      contact_email => 'jane@example.com',
      associated_event_id => $error->{id},
      type => 'default',
    },
    'feedback context';
  is tag($feedback, 'has_linked_error'), 'true', 'linked to the error';
  is $feedback->{contexts}{trace}{trace_id},
    $error->{contexts}{trace}{trace_id},
    'in the trace of the error';
  is_deeply [attachments($feedback->{id}, 2)],
    [['order.json', 'application/json'], ['screen.png', 'image/png']],
    'feedback with the attachments of the scope and of the hint';

  my $trace = $error->{contexts}{trace}{trace_id};
  my @logs = explore(
    logs => "trace:$trace",
    1,
    'message',
    'severity',
    'tags[order.id,number]',
    LOG_TIMESTAMPS,
  );
  is_deeply [map { without_timestamps($_) } @logs],
    [
      {
        message => 'Order 1 charged twice',
        severity => 'warn',
        'tags[order.id,number]' => 1,
      },
    ],
    'log of the FastCGI application';
  ok !grep({ !sent_within($_) } @logs), 'sent when the request ended' or
    diag explain \@logs;
  is_deeply
    [
      explore(tracemetrics => "trace:$trace", 1, qw(
        metric.name metric.type value
      )),
    ],
    [
      {
        'metric.name' => 'support.feedback',
        'metric.type' => 'counter',
        value => 1,
      },
    ],
    'metric of the FastCGI application';
};

# The prefork manager logs before it forks its workers, which must not send
# that again. The manager serves no request: it sends at exit.
subtest 'logs of the prefork server' => sub {
  my @logs = explore(
    logs => "release:$ENV{SENTRY_RELEASE} server.address:frontend logger.name:[Mojo::Server::Prefork,Mojo::Server::Daemon]",
    11,
    qw(message logger.name),
  );
  is_deeply
    [
      sort map {
        (my $message = "$_->{'logger.name'}: $_->{message}") =~ s/\d+/N/g;
        $message;
      } @logs,
    ],
    [
      'Mojo::Server::Daemon: Listening at "http://N.N.N.N:N"',
      'Mojo::Server::Daemon: Listening at "http://frontend:N"',
      'Mojo::Server::Prefork: Creating process id file "/tmp/frontend.pid"',
      'Mojo::Server::Prefork: Manager N started',
      'Mojo::Server::Prefork: Manager N stopped',
      ('Mojo::Server::Prefork: Stopping worker N gracefully (N seconds)') x 2,
      ('Mojo::Server::Prefork: Worker N started') x 2,
      ('Mojo::Server::Prefork: Worker N stopped') x 2,
    ],
    'each once';
};

subtest 'error raised in a module of the application' => sub {
  my $payment = $event{'frontend error /payments/'} or
    return fail 'no error of the payment';
  is_deeply
    [
      map { $_->{category} } ((entry($payment, 'breadcrumbs') //
        {})->{values} // [])->@*,
    ],
    [qw(query query query My::Shop::Checkout http My::Shop::Checkout)],
    'breadcrumbs of the queries, the logs and the call' or
    diag explain entry($payment, 'breadcrumbs');
  my ($frame) = grep {
    ($_->{function} // '') eq 'My::Shop::Checkout::charge'
  } frames($payment);
  my %vars = (($frame // {})->{vars} // {})->%*;
  my $self = delete $vars{'$self'};
  is_deeply \%vars,
    {
      '$order' => {
        id => 2,
        customer_id => 2,
        total => 19.99,
        items => [{ sku => 2, quantity => 4 }],
      },
      '$amount' => '19.99',
      '$password' => '[Filtered]',
      '@skus' => [2],
    },
    'local variables, nested data, the password filtered' or
    diag explain $frame;
  like $self,
    qr/\AMy::Shop::Checkout=HASH\(0x[0-9a-f]+\)\z/,
    'object as string';
  is_deeply $payment->{user} && { $payment->{user}->%{qw(id username)} },
    { id => 2, username => 'John Roe' },
    'user';
  is tag($payment, 'payment_provider'), 'acme-pay', 'tag';
};

# The span of a bind never names the entry, which server-side scrubbing
# would not reach in a name; db.query.text does with send_default_pii. No
# attribute carries the password.
subtest 'failed LDAP binds' => sub {
  plan skip_all => 'needs E2E_EXTENDED' if !EXTENDED;
  my $masked = 'bind uid=*,ou=people,dc=example,dc=com';
  my %text = (
    '#login' => $masked,
    'staff-sync' => 'bind uid=jane,ou=people,dc=example,dc=com',
  );
  for my $name (sort keys %text) {
    my $transaction = $event{"account transaction $name"} or next;
    is_deeply
      [
        map {
          +{
            description => $_->{description},
            text => $_->{data}{'db.query.text'},
            status => $_->{status},
            code => $_->{data}{'db.response.status_code'},
          }
        } spans($transaction, op => 'db.ldap'),
      ],
      [
        {
          description => $masked,
          text => $text{$name},
          status => 'error',
          code => '49',
        },
      ],
      "$name: span of the bind";
    my @leaked = $json->encode($transaction) =~ /(e2e-secret-\w+)/g;
    is_deeply \@leaked, [], "$name: no password in any attribute of its spans";
  }
};

# Twiggy serves the four requests at the same time; each answers from
# callbacks that run while the loop serves the others
subtest 'requests at the same time under Twiggy' => sub {
  plan skip_all => 'needs E2E_EXTENDED' if !EXTENDED;
  for my $n (1 .. 4) {
    my $transaction = $event{"twiggy transaction /waits/$n"} or next;
    is_deeply { map { ($_ => tag($transaction, $_)) } qw(waiter woken) },
      { waiter => $n, woken => $n },
      "waiter $n: tags of its callbacks";
    is_deeply [map { $_->{description} } spans($transaction, op => 'function')],
      ["wait $n"],
      "waiter $n: span of its callbacks";
    cmp_ok $transaction->{endTimestamp} - $transaction->{startTimestamp},
      '>=',
      0.2 * (5 - $n),
      "waiter $n: ends with the response";
    my ($call) = spans($transaction, op => 'http.client');
    is_deeply $call && { $call->%{qw(description origin)} },
      {
        description => "GET http://backend:5000/reservations/$n",
        origin => 'auto.http.anyevent_http',
      },
      "waiter $n: span of the AnyEvent::HTTP call";
    is
      $event{"backend transaction /reservations/$n"}{contexts}{trace}{parent_span_id},
      $call && $call->{span_id},
      "waiter $n: the call continues in the backend";
  }
  my $error = $event{'twiggy error /waits/3'} or
    return fail 'no error of waiter 3';
  is_deeply { map { ($_ => tag($error, $_)) } qw(transaction waiter woken) },
    # Relay may cluster the name of the request, the same in both events
    {
      transaction => tag(
        $event{'twiggy transaction /waits/3'} // {},
        'transaction',
      ),
      waiter => 3,
      woken => 3,
    },
    'error in the scopes of its request';
  is $error->{contexts}{trace}{trace_id},
    ($event{'twiggy transaction /waits/3'} // {})->{contexts}{trace}{trace_id},
    'in its trace';
};

# Net::Amazon::S3: a span per operation of the S3 API with the HTTP request
# below it; without send_default_pii the ids and tokens of keys are masked
subtest 'objects in S3-compatible storage' => sub {
  plan skip_all => 'needs E2E_EXTENDED' if !EXTENDED;
  my $invoice = $event{'frontend transaction /invoices/'} or
    return fail 'no transaction of the invoice';
  my @operations = sort {
    $a->{start_timestamp} <=> $b->{start_timestamp}
  } spans($invoice, origin => 'auto.object.net_amazon_s3');
  my $operation = sub ($description, $status, $key = undef) {
    return {
      description => "S3 $description",
      status => $status,
      key => $key,
      bucket => $description eq 'ListBuckets' ? undef : 'invoices',
    };
  };
  is_deeply
    [
      map {
        {
          description => $_->{description},
          status => $_->{status},
          bucket => $_->{data}{'aws.s3.bucket'},
          key => $_->{data}{'aws.s3.key'},
        }
      } @operations,
    ],
    [
      $operation->(ListBuckets => 'ok'),
      $operation->(CreateBucket => 'ok'),
      $operation->(PutObject => 'ok', 'orders/*/*.pdf'),
      $operation->(HeadObject => 'ok', 'orders/*/*.pdf'),
      $operation->(CopyObject => 'ok', 'archive/orders/*/*.pdf'),
      $operation->(GetObject => 'error', 'orders/*/reminder.pdf'),
    ],
    'a span per operation';
  my ($put) = grep { $_->{description} eq 'S3 PutObject' } @operations;
  is_deeply $put && { $put->{data}->%{qw(http.request.method url.full)} },
    {
      'http.request.method' => 'PUT',
      'url.full' => 'http://storage:9000/invoices/orders/*/*.pdf',
    },
    'the request, its URL masked like the key';
  my @requests = spans($invoice, origin => 'auto.http.lwp_useragent');
  is_deeply
    [
      map {
        my $parent = $_->{span_id};
        scalar grep { $_->{parent_span_id} eq $parent } @requests;
      } @operations,
    ],
    [(1) x @operations],
    'the HTTP request of each operation below it';
  my $stored = $json->encode($invoice);
  is_deeply [$stored =~ /(e2e-secret-\w+|AWS4-HMAC-SHA256)/g],
    [],
    'neither secret nor signature in its spans';

  # The error handler of the client API dies: the span has the status first.
  # A string, which Mojolicious wraps in a Mojo::Exception: reported as the
  # string, as under any other server.
  my $error = $event{'frontend error /mirrors/'} or
    return fail 'no error of the mirror';
  like $error->{title},
    qr/\AError: SignatureDoesNotMatch: /,
    'error: the answer of the storage';
  my $mirror = $event{'frontend transaction /mirrors/'};
  my @refused = spans($mirror, origin => 'auto.object.net_amazon_s3');
  is_deeply
    [
      map {
        { $_->%{qw(description status)}, key => $_->{data}{'aws.s3.key'} }
      } @refused,
    ],
    [
      {
        description => 'S3 PutObject',
        status => 'error',
        key => 'mirror/orders/*.pdf',
      },
    ],
    'error: the span of the refused request';
  is $error->{contexts}{trace}{trace_id},
    $mirror && $mirror->{contexts}{trace}{trace_id},
    'error: in its trace';
  my $raw = $json->encode(
    api("projects/$org/$project/events/$error->{id}/json/"),
  );
  is_deeply [$raw =~ /(e2e-secret-\w+|AWS4-HMAC-SHA256)/g],
    [],
    'error: neither secret nor signature';
};

# An error ending a job: its stack trace with the variables of the frame
# that died
subtest 'job dying' => sub {
  is $price_export,
    "price export: cannot write /srv/missing/prices.csv: No such file or directory\n",
    'no word of the SDK on its output';
  my $error = $event{'account error price-export'} or
    return fail 'no error of the job';
  my @frames = frames($error);
  is_deeply [map { $_->{function} } grep { $_->{function} } @frames],
    ['main::export_prices'],
    'its stack trace';
  my ($dying) =
    grep { ($_->{function} // '') eq 'main::export_prices' } @frames;
  is_deeply [$dying && @{$dying->{vars} // {}}{qw($file $skus)}],
    ['/srv/missing/prices.csv', [qw(BOOK-1 CD-2)]],
    'with local variables';
};

# The program gets the trace from the span of its command, in SENTRY_TRACE
# and SENTRY_BAGGAGE
subtest 'program run with backticks' => sub {
  my $request = $event{'frontend transaction /labels/'} or
    return fail 'no transaction of the request';
  my $label = $event{'frontend transaction shipping-label'} or
    return fail 'no transaction of the program';
  my ($command) = spans($request, op => 'subprocess');
  like $command && $command->{description},
    qr{\Aperl /app/bin/shipping-label\.pl 3 },
    'span of the command';
  is $label->{contexts}{trace}{trace_id},
    $request->{contexts}{trace}{trace_id},
    'the trace of the request';
  is $label->{contexts}{trace}{parent_span_id},
    $command && $command->{span_id},
    'below the span of the command';
  is_deeply [map { $_->{description} } spans($label, op => 'function')],
    ['render label'],
    'with its own spans';
};

# HTTP::Tiny follows the backend's redirect to an outside host, which is not
# among the job's trace_propagation_targets
subtest 'redirect to an outside host' => sub {
  is_deeply $tracking && $json->decode($tracking),
    { sentry_trace => JSON::PP::false, baggage => JSON::PP::false },
    'no trace headers at the outside host';
  my $job = $event{'account transaction shipment-sync'} or
    return fail 'no transaction of the job';
  my @calls = spans($job, op => 'http.client');
  is_deeply [map { { $_->%{qw(description status)} } } @calls],
    [{ description => 'GET http://backend:5000/shipments/4', status => 'ok' }],
    'one span for the redirect chain';
  is
    $event{'backend transaction /shipments/4'}{contexts}{trace}{parent_span_id},
    $calls[0] && $calls[0]{span_id},
    'the backend continues the trace';
  isnt $event{'backend transaction /tracking/4'}{contexts}{trace}{trace_id},
    $job->{contexts}{trace}{trace_id},
    'the outside host starts a trace of its own';
};

# Caught and rethrown with Try::Tiny: one event, the application's error
# with its cause
subtest 'error caught and rethrown' => sub {
  my $error = $event{'backend error /returns/5'} or
    return fail 'no error of the return';
  is $count{'backend error /returns/5'}, 1, 'one event';
  is_deeply
    [
      map { { $_->%{qw(type value)} } } (entry($error, 'exception') //
        {})->{values}->@*,
    ],
    [
      { type => 'Error', value => 'carrier refused the pickup' },
      { type => 'My::Shop::ReturnFailed', value => 'return of order 5 failed' },
    ],
    'the error and its cause';
};

# A message with attach_stacktrace: the stack of where it was captured, as
# synthetic exception, which Sentry titles by the function of the top frame
# (https://develop.sentry.dev/sdk/telemetry/errors/#synthetic-exceptions)
subtest 'message with stack trace' => sub {
  my $message = $event{'account error stock-alert'} or
    return fail 'no message of the job';
  is_deeply { $message->%{qw(title message)} },
    { title => 'main::check_stock', message => 'stock of BOOK-1 low: 2 left' },
    'the message';
  my $exception =
    ((entry($message, 'exception') // {})->{values} // [])->[0] // {};
  is_deeply
    [
      $exception->{value},
      $exception->{mechanism}{synthetic},
      [
        map { $_->{function} }
          grep { $_->{function} }
          ($exception->{stacktrace}{frames} // [])->@*,
      ],
    ],
    ['stock of BOOK-1 low: 2 left', JSON::PP::true, ['main::check_stock']],
    'the stack of its place as synthetic exception';
};

# Graphics::Magick through a subclass, under FastCGI, next to the database
# and the storage; a failed Read of either module is an error of its span.
# Without send_default_pii, paths keep only their extension.
subtest 'images with Graphics::Magick and Image::Magick' => sub {
  plan skip_all => 'needs E2E_EXTENDED' if !EXTENDED;
  my $avatar = $event{'account transaction #avatar'} or
    return fail 'no transaction of the avatar';
  my @images = map { { $_->%{qw(op description status)} } }
    sort { $a->{start_timestamp} <=> $b->{start_timestamp} }
    spans($avatar, origin => 'auto.image.graphics_magick');
  is_deeply \@images,
    [
      { op => 'image.read', description => 'Read xc:white', status => 'ok' },
      {
        op => 'image.write',
        description => 'Write [Filtered].png',
        status => 'ok',
      },
      {
        op => 'image.read',
        description => 'Read [Filtered].png',
        status => 'error',
      },
      {
        op => 'image.read',
        description => 'Read [Filtered].png',
        status => 'ok',
      },
      { op => 'image.process', description => 'Resize', status => 'ok' },
      { op => 'image.write', description => 'ImageToBlob', status => 'ok' },
    ],
    'Graphics::Magick: a span per method of the subclass, a failed Read an error';
  # The statement as the application wrote it, over several lines
  ok(
    (
      grep { $_->{description} =~ /\ASELECT name\s+FROM customers\s/ } spans(
        $avatar,
        op => 'db',
      )
    ),
    'with the query',
  );
  is_deeply
    [
      map { $_->{description} } spans(
        $avatar,
        origin => 'auto.object.net_amazon_s3',
      ),
    ],
    ['S3 CreateBucket', 'S3 PutObject'],
    'with the storage';

  my ($watermark) = grep { $_->{description} eq 'Read [Filtered].png' } spans(
    $event{'frontend transaction /thumbnails/'},
    origin => 'auto.image.image_magick',
  );
  is $watermark && $watermark->{status},
    'error',
    'Image::Magick: a failed Read an error';
};

# The error has the flags of its request in the order evaluated, each span
# those evaluated while it was active
subtest 'feature flags' => sub {
  my $error = $event{'frontend error /offers/'} or
    return fail 'no error of the offer';
  # As stored: the event's API names the type of every context it does not know "default"
  my $stored = api("projects/$org/$project/events/$error->{id}/json/");
  is_deeply $stored->{contexts}{flags},
    {
      type => 'flags',
      values => [
        { flag => 'free-shipping', result => JSON::PP::false },
        { flag => 'new-pricing', result => JSON::PP::true },
      ],
    },
    'error: the flags of its request';
  my $offer = $event{'frontend transaction /offers/'} or
    return fail 'no transaction of the offer';
  my %flags = map {
    /\Aflag\.evaluation\./ ? ($_ => $offer->{contexts}{trace}{data}{$_}) : ()
  } keys(($offer->{contexts}{trace}{data} // {})->%*);
  is_deeply \%flags,
    { 'flag.evaluation.free-shipping' => JSON::PP::false },
    'root span: its flag';
  my ($pricing) = spans($offer, description => 'price offer');
  is_deeply
    $pricing &&
      {
        map { /\Aflag\.evaluation\./ ? ($_ => $pricing->{data}{$_}) : () } keys(
          ($pricing->{data} // {})->%*
        ),
      },
    { 'flag.evaluation.new-pricing' => JSON::PP::true },
    'span: its flag';
};

# A named lock is no slow query, its name a literal like any other; a
# statement whose rows are fetched one by one has its span (sent when it
# ends, before the fetches: no rows); a slow statement tells where in the
# code it was run
subtest 'locks, fetches and the source of slow statements' => sub {
  my $report = $event{'frontend transaction /stock-report'} or
    return fail 'no transaction of the report';
  is_deeply
    [
      map { [$_->{description}, $_->{data}{'db.query.text'}] } spans(
        $report,
        op => 'db.lock',
      ),
    ],
    [(map { [$_, $_] } 'SELECT GET_LOCK(?, ?)', 'SELECT RELEASE_LOCK(?)')],
    'locks: op db.lock';
  my ($stock) = grep {
    $_->{description} =~ /\ASELECT sku, quantity\s+FROM stock/
  } spans($report, op => 'db');
  ok $stock, 'fetched: the span of the statement';
  my ($slow) = grep { $_->{description} =~ /SLEEP/ } spans($report, op => 'db');
  # The function qualified with its package, as code.function.name
  is_deeply
    $slow &&
      {
        map { ($_ => $slow->{data}{$_}) } qw(
          code.function.name code.function code.namespace
        ),
      },
    {
      'code.function.name' => 'main::valued_skus',
      'code.function' => undef,
      'code.namespace' => undef,
    },
    'slow: its function';
  like $slow && $slow->{data}{'code.file.path'},
    qr{frontend\.pl\z},
    'slow: its file';
  like $slow && $slow->{data}{'code.line.number'},
    qr/\A[1-9][0-9]*\z/,
    'slow: its line';
};

# The code that sent an outgoing request (threshold 0 in frontend.pl): of a
# blocking request, and of one whose response came in the event loop
subtest 'source of outgoing requests' => sub {
  # The plugin names route actions after their route (Sub::Util); the
  # Mojo::UserAgent call sits in a callback inside the action
  for my $call (
    ['LWP::UserAgent', $lwp, 'main::GET /orders/:id'],
    ['Mojo::UserAgent', $mojo, 'main::__ANON__'],
  ) {
    my ($client, $span, $function) = $call->@*;
    my $data = $span ? $span->{data} : {};
    is $data->{'code.function.name'},
      $function,
      "$client: the function that sent it";
    like $data->{'code.file.path'}, qr{frontend\.pl\z}, "$client: its file";
    like $data->{'code.line.number'}, qr/\A[1-9][0-9]*\z/, "$client: its line";
  }
};

# A span per BEGIN, COMMIT and ROLLBACK, and one over each txn_do with the
# statements of the transaction below it, as DBIx::Class wrote them
subtest 'database transactions' => sub {
  is_deeply span_tree($event{'backend transaction /transfers/1'}),
    [
      'db.sql.transaction My::Shop::Warehouse::_transfer',
      [
        'db BEGIN',
        'db SELECT me.sku, me.quantity FROM stock me WHERE ( me.sku = ? )',
        'db UPDATE stock SET quantity = quantity - ? WHERE ( sku = ? )',
        'db INSERT INTO stock_moves ( note, quantity, sku) VALUES ( ?, ?, ? )',
        'db SELECT me.sku, me.quantity FROM stock me WHERE ( me.sku = ? )',
        'db UPDATE stock SET quantity = quantity + ? WHERE ( sku = ? )',
        'db INSERT INTO stock_moves ( note, quantity, sku) VALUES ( ?, ?, ? )',
        'db COMMIT',
      ],
    ],
    'txn_do: the transaction';
  # Rolled back, caught by Try::Tiny: no event, and the local variables of
  # the failing code (a ResultSet) cost no query
  is_deeply span_tree($event{'backend transaction /transfers/2'}),
    [
      'db.sql.transaction My::Shop::Warehouse::_transfer [error]',
      [
        'db BEGIN',
        'db SELECT me.sku, me.quantity FROM stock me WHERE ( me.sku = ? )',
        'db UPDATE stock SET quantity = quantity - ? WHERE ( sku = ? )',
        'db INSERT INTO stock_moves ( note, quantity, sku) VALUES ( ?, ?, ? )',
        'db SELECT me.sku, me.quantity FROM stock me WHERE ( me.sku = ? )',
        'db ROLLBACK',
      ],
    ],
    'txn_do: the failing transaction';
  ok !(grep { /\Abackend error \/transfers\// } keys %count),
    'txn_do: no event of the caught error';
  is_deeply span_tree($event{'backend transaction /deliveries/3'}),
    [
      'db BEGIN',
      'db INSERT INTO stock_moves ( note, quantity, sku) VALUES ( ?, ?, ? )',
      'db SELECT me.sku, me.quantity FROM stock me WHERE ( me.sku = ? )',
      'db UPDATE stock SET quantity = quantity + ? WHERE ( sku = ? )',
      'db COMMIT',
    ],
    'txn_begin, committed in another method';
  # AutoCommit back on commits the empty transaction after the rollback
  is_deeply span_tree($event{'backend transaction /stocktakes/4'}),
    [
      'db BEGIN',
      'db CALL reserve_stock(?, ?)',
      'db CREATE TEMPORARY TABLE counted AS SELECT sku, quantity FROM stock',
      'db SELECT quantity FROM counted WHERE sku = ?',
      'db DROP TEMPORARY TABLE counted',
      'db ROLLBACK',
      'db COMMIT',
    ],
    'DBI with AutoCommit off, rolled back';

  my $tree = [
    'db BEGIN',
    'db SELECT quantity FROM stock WHERE sku = ? FOR UPDATE',
    'db UPDATE stock SET quantity = ? WHERE sku = ?',
    'db COMMIT',
  ];
  is_deeply span_tree($event{"backend transaction /recounts/3/$_"}),
    $tree,
    "lock: the $_ transaction"
    for qw(hold wait);
  my ($waiting) = grep { $_->{description} =~ /\bFOR\s+UPDATE\z/ } spans(
    $event{'backend transaction /recounts/3/wait'},
    op => 'db',
  );
  cmp_ok $waiting && $waiting->{timestamp} - $waiting->{start_timestamp},
    '>',
    1,
    'lock: the wait in its statement';
  my ($commit) = spans(
    $event{'backend transaction /recounts/3/hold'},
    description => 'COMMIT',
  );
  cmp_ok $waiting && $waiting->{timestamp},
    '>=',
    $commit && $commit->{start_timestamp},
    'lock: over once the holder commits';
};

# GraphQL errors are an event of their own (capture_failed_requests), and
# the application's error after them has the GraphQL request as a context
subtest 'GraphQL client' => sub {
  my $parcel = $event{'frontend transaction /parcels/'} or
    return fail 'no transaction of the parcel';
  my ($call) = spans($parcel, op => 'http.client');
  is_deeply
    $call &&
      {
        $call->%{qw(description)},
        map { ($_ => $call->{data}{$_}) } qw(
          graphql.operation.type graphql.operation.name
        ),
      },
    {
      description => 'POST http://backend:5000/graphql (query ShipmentStatus)',
      'graphql.operation.type' => 'query',
      'graphql.operation.name' => 'ShipmentStatus',
    },
    'span: the operation, named by the document';
  is $event{'backend transaction /graphql'}{contexts}{trace}{parent_span_id},
    $call && $call->{span_id},
    'the carrier continues the trace';

  is $count{'frontend error /parcels/'}, 1, 'one event';
  my $error = $event{'frontend error /parcels/'} or
    return fail 'no error of the parcel';
  my $stored = api("projects/$org/$project/events/$error->{id}/json/");
  # A context: the event's request is the one served
  my $graphql = $stored->{contexts}{graphql_request} // {};
  is_deeply { $graphql->%{qw(method url operation_type operation_name)} },
    {
      method => 'POST',
      url => 'http://backend:5000/graphql',
      operation_type => 'query',
      operation_name => 'ShipmentStatus',
    },
    'error: the GraphQL request';
  ok !exists $graphql->{data},
    'error: without its document and variables (no PII)';
  like $stored->{exception}{values}[-1]{value},
    qr/"message":"no shipment 7"/,
    'error: the application\'s, with the errors';
  my ($crumb) = grep {
    ($_->{type} // '') eq 'graphql'
  } ($stored->{breadcrumbs}{values} // [])->@*;
  is_deeply
    $crumb &&
      {
        $crumb->%{qw(category level)},
        map { ($_ => $crumb->{data}{$_}) } qw(operation_type operation_name),
      },
    {
      category => 'query',
      level => 'error',
      operation_type => 'query',
      operation_name => 'ShipmentStatus',
    },
    'error: breadcrumb of the failed request';

  is $count{'frontend client_error /parcels/'}, 1, 'client error: one event';
  my $client_error = $event{'frontend client_error /parcels/'} or
    return fail 'no client error of the parcel';
  my $client = api("projects/$org/$project/events/$client_error->{id}/json/");
  is_deeply
    [
      $client->{exception}{values}[-1]->@{qw(type value)},
      $client->{fingerprint},
    ],
    [
      'GraphQLClientError',
      'GraphQL request failed: query ShipmentStatus',
      ['ShipmentStatus', 'query', '200'],
    ],
    'client error: the operation, fingerprinted by operation and status';
  is $client->{contexts}{trace}{trace_id},
    $error->{contexts}{trace}{trace_id},
    'client error: in the trace of the request';
  is_deeply [$json->encode($stored) =~ /(e2e-secret-\w+)/g],
    [],
    'error: without the credentials';
};

# Rate-limited spans make the job (direct transport) and the worker
# (sender process) sample less, counted as backpressure; a limit of logs
# alone does not
subtest 'backpressure' => sub {
  plan skip_all => 'needs E2E_EXTENDED' if !EXTENDED;
  for my $scenario (qw(job worker logs)) {
    my @envelopes = grep { $_->{scenario} eq $scenario } @backpressure;
    ok $envelopes[0] && $envelopes[0]{limited},
      "$scenario: the first envelope rate-limited";
    my @sent = grep {
      !$_->{limited} && grep { $_->{type} eq 'span' } $_->{items}->@*
    } @envelopes;
    my %rates = map { ($_->{sample_rate} // 'none') => 1 } @sent;
    my $backpressure = sum0 map { $_->{quantity} }
      grep { $_->{reason} eq 'backpressure' && $_->{category} eq 'span' }
      map { ($_->{report}{discarded_events} // [])->@* }
      grep { $_->{type} eq 'client_report' }
      map { $_->{items}->@* }
      @envelopes;
    if ($scenario eq 'logs') {
      is scalar @sent, 60, "$scenario: the spans of every later root span sent";
      is_deeply [sort keys %rates], ['1'], "$scenario: at the configured rate";
      is $backpressure, 0, "$scenario: none dropped for backpressure";
    } else {
      ok @sent, "$scenario: spans sent after the limit";
      is_deeply [sort keys %rates], ['0.5'], "$scenario: at half the rate";
      cmp_ok $backpressure,
        '>',
        0,
        "$scenario: the others counted as backpressure";
    }
  }
};

# A span per operation on a whole archive, none per member added; a read
# that fails is an error of its span
subtest 'ZIP archives' => sub {
  my $export = $event{'account transaction #export'} or
    return fail 'no transaction of the export';
  my @operations = sort { $a->{start_timestamp} <=> $b->{start_timestamp} }
    grep { $_->{op} =~ /\Afile\.zip\./ }
    (entry($export, 'spans') // [])->@*;
  is_deeply
    [
      map {
        join ' ',
          $_->{op},
          $_->{description},
          ($_->{status} // '') eq 'error' ? 'error' : ()
      } @operations,
    ],
    [
      'file.zip.add [Filtered]',
      'file.zip.write [Filtered].zip',
      'file.zip.read [Filtered].zip',
      'file.zip.extract [Filtered].zip', # the archive extracted from
      'file.zip.read [Filtered].zip error',
    ],
    'a span per operation, without file names (no PII)';
  my ($read) = grep {
    $_->{op} eq 'file.zip.read' && ($_->{status} // '') ne 'error'
  } @operations;
  ok $read && $read->{data}{'file.size'} > 0, 'the size of the archive' or
    diag explain $read && $read->{data};
  ok !(grep { exists $_->{data}{'file.path'} } @operations),
    'no paths (no PII)';
};

# The rows of a TMPL_LOOP are no templates of their own
subtest 'template with a loop' => sub {
  plan skip_all => 'needs E2E_EXTENDED' if !EXTENDED;
  is_deeply
    [
      map { $_->{description} } spans(
        $event{'account transaction #staff'},
        op => 'template.render',
      ),
    ],
    ['staff.html'],
    'HTML::Template: one span for a template with a loop';
};

subtest 'credentials stay out of an error' => sub {
  my $refund = $event{'backend error /refunds'} or
    return fail 'no error of the refund';
  my $stored = $json->encode(
    api("projects/$org/$project/events/$refund->{id}/json/"),
  );
  my @leaked = $stored =~ /(e2e-secret-\w+)/g;
  is_deeply \@leaked, [], 'no credential anywhere in the event';
  ok(
    (grep { ($_->{vars} // {})->{'$env'} } frames($refund)),
    'with the PSGI environment',
  );
};

subtest 'connections to Sentry' => sub {
  ok keys %connections_busy, 'kept for the next requests' or
    diag explain \%connections_busy;
  is_deeply [grep { $connections_busy{$_} > 1 } sort keys %connections_busy],
    [],
    'at most one per process' or diag explain \%connections_busy;
  is_deeply \%connections_idle, {}, 'closed when unused' or
    diag explain \%connections_idle;
};

subtest 'connections to the database' => sub {
  my @connects = grep { ($_->{description} // '') eq 'connect' }
    map { spans($_, op => 'db') }
    values %event;
  ok @connects, 'spans of connecting';
  is_deeply [grep { ($_->{data}{'db.user'} // '') ne 'shop' } @connects],
    [],
    'with the database user';
};

subtest 'origin of root spans and spans' => sub {
  my %transaction = (
    frontend => 'auto.http.mojolicious',
    hypnotoad => 'auto.http.mojolicious',
    account => 'auto.http.cgi_application', # adopted from FCGI
    backend => 'auto.http.plack',
    twiggy => 'auto.http.plack',
    modperl => 'auto.http.cgi_application', # adopted from mod_perl
    cgi => 'auto.http.cgi',
  );
  # By op, or by op and database system where ops are shared (db.query)
  my %span = (
    db => qr/\Aauto\.db\.(?:dbi|dbix_class|mongodb|elasticsearch)\z/,
    'db.query redis' => qr/\Aauto\.db\.redis\z/,
    'cache.get' => qr/\Aauto\.cache\.memcached\z/,
    'cache.put' => qr/\Aauto\.cache\.memcached\z/,
    'http.client' => qr/\Aauto\.http\.(?:lwp_useragent|mojo_useragent|http_tiny|anyevent_http)\z/,
    function => qr/\Amanual\z/, # the applications' own spans
    'template.render' => qr/\Aauto\.template\.(?:mojo_template|template_toolkit|html_template|libxslt)\z/,
  );
  my @wrong;
  for my $name (sort grep { / transaction / } keys %event) {
    my ($service) = split ' ', $name;
    my $origin = $event{$name}{contexts}{trace}{origin} // '';
    my $expected =
      {
        'account transaction order-summary' => 'manual',
        'account transaction staff-sync' => 'manual',
        'frontend transaction shipping-label' => 'manual',
        'account transaction shipment-sync' => 'manual',
        'cgi transaction #front' => 'auto.http.cgi_application', # adopted from CGI
        'cgi transaction GET /storefront/front' => 'auto.http.cgi_application',
        'cgi transaction GET /:app/:rm' => 'auto.http.cgi_application',
      }->{$name} // $transaction{$service};
    push @wrong, "$name: $origin" if $origin ne $expected;
    for my $span ((entry($event{$name}, 'spans') // [])->@*) {
      my $origin = $span->{origin} // '';
      my $system = $span->{data}{'db.system.name'} // '';
      push @wrong, "$name: $span->{op} $origin"
        if $origin !~
          ($span{"$span->{op} $system"} // $span{$span->{op}} // qr/\Aauto\./);
    }
  }
  is_deeply \@wrong, [], 'origin of each integration';
};

subtest 'frontend request' => sub {
  plan skip_all => 'not in Sentry' if !$order;
  my $trace = $order->{contexts}{trace};
  is $trace->{op}, 'http.server', 'op';
  is $trace->{status}, 'ok', 'status';

  my @queries = queries($order);
  # Statements as written, some over several lines
  is_deeply [map { $_->{description} =~ s/\s+/ /gr } @queries],
    [
      'SELECT o.id, o.total, c.id AS customer_id, c.name AS customer FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.id = ?',
      'SELECT sku, quantity FROM order_lines WHERE order_id = ? ORDER BY sku',
      'UPDATE orders SET total = total WHERE id = ?',
    ],
    'a span per query, with the query as description';
  is_deeply [map { $_->{data}{'db.system.name'} } @queries],
    [('mysql') x 3],
    'db.system.name';

  for my $client (grep { defined } $lwp, $mojo) {
    is $client->{status}, 'ok', "$client->{description}: status";
    # Encoded, because is() would take the string "200" for 200. The API
    # names http.response.status_code by its search alias
    is $json->encode([$client->{data}{'http.response_status_code'}]),
      '[200]',
      "$client->{description}: status code as number";
  }
  ok $lwp, 'span of the LWP::UserAgent call';
  ok $mojo, 'span of the Mojo::UserAgent call';

  my ($template) = spans($order, op => 'template.render');
  ok $template, 'span of the template';

  # Behind nginx, not the address Mojolicious listens on
  is(
    (entry($order, 'request') // {})->{url},
    stored_url(FRONTEND . '/orders/1'),
    'URL the client requested',
  );
};

# Each service reads Memcached and Redis and renders with Template Toolkit,
# as most applications do
subtest 'caches and templates' => sub {
  my %cases = (
    'frontend transaction /orders/' => [
      'cache.get receipt:*',
      'cache.put receipt:*',
      "db.query INCR 'order:views:*'",
      'template.render receipt.html.tt',
    ],
    'frontend transaction /recommendations/' => [
      'cache.get recommendations:*',
      'cache.put recommendations:*',
      "db.query INCR 'recommendations:requests:*'",
    ],
    'account transaction #customer' => [
      'cache.get customer:*',
      'cache.put customer:*',
      "db.query INCR 'customer:views:*'",
      'template.render customer.tt',
    ],
    'account transaction #profile' => [
      'cache.get recommendations:*',
      'cache.put recommendations:*',
      "db.query INCR 'profile:views:*'",
      'template.render profile.tt',
    ],
  );
  for my $case (sort keys %cases) {
    my $event = $event{$case} or next;
    is_deeply [cache_spans($event)], $cases{$case}, $case;
  }

  is_deeply
    [sort map { $_->{description} } spans($order, op => 'template.render')],
    ['order.html.ep', 'receipt.html.tt'],
    'Mojolicious and Template Toolkit templates';
};

subtest 'Mojolicious and FastCGI call each other' => sub {
  my $customer = $event{'account transaction #customer'};
  my $loyalty = $event{'frontend transaction /loyalty/'};
  plan skip_all => 'not in Sentry' if !$order || !$customer || !$loyalty;
  my ($call) = spans(
    $order,
    op => 'http.client',
    description => 'GET http://web/account/',
  );
  my $trace = $customer->{contexts}{trace};
  is $trace->{trace_id},
    $order->{contexts}{trace}{trace_id},
    'FastCGI: trace id';
  is $trace->{parent_span_id},
    $call && $call->{span_id},
    'FastCGI: parent is the span of the call';
  # The first request of its FastCGI process, which initializes the SDK
  cmp_ok overhead($call, $customer),
    '<',
    CALL_OVERHEAD,
    'FastCGI: call barely longer than the callee';

  my ($back) = spans(
    $customer,
    op => 'http.client',
    description => 'GET http://web/loyalty/1',
  );
  is $loyalty->{contexts}{trace}{trace_id},
    $trace->{trace_id},
    'back in Mojolicious: trace id';
  is $loyalty->{contexts}{trace}{parent_span_id},
    $back && $back->{span_id},
    'back in Mojolicious: parent is the span of the call';
  is(
    (entry($loyalty, 'request') // {})->{url},
    'http://web/loyalty/1',
    'Mojolicious: URL of the request',
  );
};

subtest 'FastCGI application' => sub {
  my $profile = $event{'account transaction #profile'};
  my $callee = $event{'frontend transaction /recommendations/'};
  plan skip_all => 'not in Sentry' if !$profile;
  my $trace = $profile->{contexts}{trace};
  is $profile->{title},
    'GET My::Shop::Account#profile',
    'named after method, class and run mode';
  # The plugin initializes during a request, whose %ENV is the request's
  is_deeply [map { tag($profile, $_) } qw(release environment)],
    [$ENV{SENTRY_RELEASE}, $ENV{SENTRY_ENVIRONMENT}],
    'release and environment from the environment of the service';
  is $trace->{op}, 'http.server', 'op';
  is $trace->{status}, 'ok', 'status';
  ok !$trace->{parent_span_id}, 'starts the trace';
  is(
    (entry($profile, 'request') // {})->{url},
    stored_url(FRONTEND . '/account/'),
    'URL the client requested',
  );

  my ($query) = queries($profile);
  is $query && $query->{description} =~ s/\s+/ /gr,
    'SELECT id, total FROM orders WHERE customer_id = ? ORDER BY id',
    'span of the query';
  my ($call) = spans(
    $profile,
    op => 'http.client',
    description => 'GET http://web/recommendations/1',
  );
  ok $call, 'span of the LWP::UserAgent call';
  is $callee && $callee->{contexts}{trace}{parent_span_id},
    $call && $call->{span_id},
    'its call continues in Mojolicious';

  my ($template) = spans($profile, op => 'template.render');
  is $template && $template->{description},
    'profile.tt',
    'span of the template';
};

# Applications name the request after what it turned out to serve, through
# the scope
subtest 'request named by the application' => sub {
  my $books = $event{'account transaction Books'};
  my $music = $event{'account transaction Music'};
  my $error = $event{'account error Music'};
  plan skip_all => 'not in Sentry' if !$books || !$music || !$error;
  is $books->{title}, 'GET Books', 'name';
  is tag($error, 'transaction'), 'GET Music', 'error: transaction';
  is tag($books, 'product_kind'), 'Books', 'tag set with the name';
  is $music->{contexts}{trace}{status}, 'error', 'status of the failed one';
  is tag($error, 'product_kind'), 'Music', 'error: tag';
  is $error->{contexts}{trace}{span_id},
    $music->{contexts}{trace}{span_id},
    'error: in the root span of its request';
};

subtest 'Template Toolkit error through CGI::Application::Plugin::TT' => sub {
  my $error = $event{'account error #invoice'};
  my $tx = $event{'account transaction #invoice'};
  plan skip_all => 'not in Sentry' if !$error || !$tx;
  my $exception = (entry($error, 'exception') // {})->{values}[-1];
  like $exception->{value}, qr/invoice\.tt/, 'message names the template';
  my @functions =
    map { $_->{function} // '' } ($exception->{stacktrace}{frames} // [])->@*;
  ok(
    (grep { $_ eq 'My::Shop::Account::invoice' } @functions),
    'the run mode is in the stack trace',
  ) or diag explain \@functions;
  my ($template) = spans(
    $tx,
    op => 'template.render',
    description => 'invoice.tt',
  );
  is $template && $template->{status}, 'error', 'span of the failed render';
};

# Named after the rule of the dispatch table; a run mode the application
# lacks answers 404 (an error of its span), but is no error event
subtest 'CGI::Application::Dispatch' => sub {
  my $front = $event{'cgi transaction GET /storefront/front'};
  my $missing = $event{'cgi transaction GET /:app/:rm'};
  plan skip_all => 'not in Sentry' if !$front || !$missing;
  is_deeply
    [map { [$_->{title}, $_->{contexts}{trace}{status}] } $front, $missing],
    [['GET /storefront/front', 'ok'], ['GET /:app/:rm', 'error']],
    'named after the rule';
  my $query = $http->www_form_urlencode({
    project => $project_id,
    statsPeriod => '1h',
    field => 'id',
    query => qq{e2e_run:$run event.type:error transaction:"GET /:app/:rm"},
  });
  is_deeply [api_rows("organizations/$org/events/?$query")],
    [],
    'no error for the unknown run mode';
};

subtest 'unknown run mode' => sub {
  my $tx = $event{'account transaction #AUTOLOAD'};
  plan skip_all => 'not in Sentry' if !$tx;
  # The context with the requested run mode goes with errors only: root
  # spans carry the contexts Sentry's conventions know
  is $tx->{title}, 'GET My::Shop::Account#AUTOLOAD', 'named after the fallback';
};

# Grouping: a script's frames count by file name, not by the directory it is
# deployed to or the package mod_perl compiles it into
subtest 'answers error_mode gives to exceptions' => sub {
  my $redirect = $event{'account transaction #history'};
  my $missing = $event{'account transaction #order'};
  plan skip_all => 'not in Sentry' if !$redirect || !$missing;
  is $redirect->{contexts}{trace}{status}, 'ok', 'redirect: status';
  is $missing->{contexts}{trace}{status}, 'error', 'not found: status';
  my $errors =
    api(
      "organizations/$org/events/?" .
        $http->www_form_urlencode({
          project => $project_id,
          statsPeriod => '1h',
          field => 'transaction',
          query => "e2e_run:$run event.type:error",
        }),
    )->{data};
  is_deeply
    [grep { /#(?:history|order)\z/ } map { $_->{transaction} } $errors->@*],
    [],
    'no errors';
};

subtest 'grouping of script errors' => sub {
  my $report = $event{'modperl error #crash http://modperl:8080/'};
  my $summary = $event{'modperl error /registry/summary.pl'};
  my $previous = $event{'modperl error /previous/registry/report.pl'};
  plan skip_all => 'not in Sentry' if !$report || !$summary || !$previous;
  isnt $summary->{groupID}, $report->{groupID}, 'another script: another issue';
  is $previous->{groupID},
    $report->{groupID},
    'another directory: the same issue';
};

subtest 'error in a Mojolicious template' => sub {
  my $error = $event{'frontend error /coupons/'};
  my $tx = $event{'frontend transaction /coupons/'};
  plan skip_all => 'not in Sentry' if !$error || !$tx;
  my $frames =
    ((entry($error, 'exception') // {})->{values}[-1]{stacktrace} //
      {})->{frames} // [];
  my $frame = $frames->[-1] // {};
  is_deeply [@$frame{qw(filename lineNo)}],
    ['coupon.html.ep', 2],
    'top frame is the template line' or
    diag explain [map { [@$_{qw(function filename lineNo)}] } @$frames];
  my ($template) = spans(
    $tx,
    op => 'template.render',
    description => 'coupon.html.ep',
  );
  ok $template, 'span of the template';
  is $template && $template->{status}, 'error', 'span of the failed render';
};

subtest 'hypnotoad hot deployment' => sub {
  my $slow = $event{'hypnotoad transaction /slow'};
  plan skip_all => 'not in Sentry' if !$slow;
  is $slow->{contexts}{trace}{status}, 'ok', 'request in flight ends ok';
  is $count{'hypnotoad transaction /slow'}, 1, 'and is sent once';
  is $count{'hypnotoad error'} // 0, 0, 'no errors from the restart';
};

subtest 'error across Mojolicious and FastCGI' => sub {
  my $redeem = $event{'account transaction #redeem'};
  my $error = $event{'account error #redeem'};
  my $failed = $event{'account client_error #redeem'};
  my $voucher = $event{'frontend error /vouchers/'};
  my $vouchers = $event{'frontend transaction /vouchers/'};
  plan skip_all => 'not in Sentry'
    if !$redeem || !$error || !$voucher || !$vouchers;
  is $redeem->{contexts}{trace}{status}, 'error', 'FastCGI: status';
  my $exception = (entry($error, 'exception') // {})->{values}[-1];
  like $exception->{value}, qr/\Avoucher service: 500\b/, 'FastCGI: message';
  is $exception->{mechanism}{handled}, JSON::PP::false, 'FastCGI: unhandled';
  is $error->{contexts}{trace}{span_id},
    $redeem->{contexts}{trace}{span_id},
    'FastCGI: in the root span of its request';

  $exception = (entry($voucher, 'exception') // {})->{values}[-1];
  is $exception->{value}, 'voucher expired', 'Mojolicious: message';
  is $voucher->{contexts}{trace}{span_id},
    $vouchers->{contexts}{trace}{span_id},
    'Mojolicious: in the root span of its request';
  is $voucher->{contexts}{trace}{trace_id},
    $error->{contexts}{trace}{trace_id},
    'both in one trace';

  # The failed call of the FastCGI application, without personal data
  my $stored =
    $failed && api("projects/$org/$project/events/$failed->{id}/json/");
  is_deeply
    $stored &&
      [
        $stored->{exception}{values}[-1]->@{qw(type value)},
        exists $stored->{request}{headers},
        $stored->{contexts}{response}{status_code},
        $stored->{contexts}{trace}{trace_id},
      ],
    [
      'HTTPClientError',
      'HTTP Client Error with status code: 500 from http://web',
      !!0,
      500,
      $error->{contexts}{trace}{trace_id},
    ],
    'FastCGI: the failed call as client error, without headers';
};

subtest 'backend requests continue the trace of the calls' => sub {
  for ([$prices, $lwp, 'LWP::UserAgent'], [$stock, $mojo, 'Mojo::UserAgent']) {
    my ($callee, $client, $name) = @$_;
    ok $callee && $client, "$name: call and callee in Sentry" or next;
    my $trace = $callee->{contexts}{trace};
    is $trace->{trace_id},
      $order->{contexts}{trace}{trace_id},
      "$name: trace id";
    is $trace->{parent_span_id},
      $client->{span_id},
      "$name: parent is the span of the call";

    # Sending to Sentry must not delay the response
    cmp_ok overhead($client, $callee),
      '<',
      CALL_OVERHEAD,
      "$name: call barely longer than the callee";
  }
};

subtest 'backend request' => sub {
  plan skip_all => 'not in Sentry' if !$stock;
  my ($query) = spans($stock, op => 'db');
  ok $query, 'span of the query' or return;
  like $query->{data}{'db.system.name'},
    qr/\A(?:mysql|mariadb)\z/,
    'db.system.name';

  # The attributes http.request.header.<name> are lists of strings, which
  # Sentry does not store (yet); the user agent it keeps
  is $stock->{contexts}{trace}{data}{'user_agent.original'},
    'Mojolicious (Perl)',
    'user agent of the request';
};

subtest 'error in the backend' => sub {
  my $error = $event{'backend error /pay'};
  my $pay = $event{'backend transaction /pay'};
  plan skip_all => 'not in Sentry' if !$error || !$pay;
  my $exception = (entry($error, 'exception') // {})->{values}[-1];
  is $exception->{value}, 'card declined', 'message';
  is $exception->{mechanism}{handled}, JSON::PP::false, 'unhandled';
  is $error->{contexts}{trace}{trace_id},
    $pay->{contexts}{trace}{trace_id},
    'in the trace of its request';
  is $error->{contexts}{trace}{span_id},
    $pay->{contexts}{trace}{span_id},
    'in the root span of its request';
  my $checkout = $event{'frontend transaction /checkout'} // {};
  is $error->{contexts}{trace}{trace_id},
    $checkout->{contexts}{trace}{trace_id},
    'in the trace of the frontend request';
};

subtest 'mod_perl application' => sub {
  my $page = $event{'frontend transaction /reports/'};
  my $report = $event{'modperl transaction #report'};
  plan skip_all => 'not in Sentry' if !$page || !$report;
  my $trace = $report->{contexts}{trace};
  is $report->{title},
    'GET My::Shop::Report#report',
    'named after method, class and run mode';
  is $trace->{op}, 'http.server', 'op';
  is $trace->{status}, 'ok', 'status';

  my ($query) = queries($report);
  is $query && $query->{description} =~ s/\s+/ /gr,
    'SELECT SUM(quantity) FROM order_lines WHERE order_id = ?',
    'span of the query';

  my ($call) = spans($page, op => 'http.client');
  is $trace->{trace_id},
    $page->{contexts}{trace}{trace_id},
    'trace of the frontend';
  is $trace->{parent_span_id},
    $call && $call->{span_id},
    'parent is the frontend\'s span of the call';

  my ($discounts) = spans($report, op => 'http.client');
  my $callee = $event{'backend transaction /discounts/1'} // {};
  is $callee->{contexts}{trace}{parent_span_id},
    $discounts && $discounts->{span_id},
    'its call continues in the backend';
  is_deeply [cache_spans($report)],
    [
      'cache.get report:*',
      'cache.put report:*',
      "db.query INCR 'report:views:*'",
    ],
    'spans of Memcached and Redis';
  is(
    (entry($report, 'request') // {})->{url},
    'http://modperl:8080/registry/report.pl',
    'URL of the request',
  );
};

subtest 'error in mod_perl' => sub {
  my $error = $event{'modperl error #crash http://modperl:8080/'};
  my $crash = $event{'modperl transaction #crash http://modperl:8080/'};
  plan skip_all => 'not in Sentry' if !$error || !$crash;
  my $exception = (entry($error, 'exception') // {})->{values}[-1];
  is $exception->{value}, 'report generator failed', 'message';
  is $exception->{mechanism}{handled}, JSON::PP::false, 'unhandled';
  is $error->{contexts}{trace}{span_id},
    $crash->{contexts}{trace}{span_id},
    'in the root span of its request';
  my $page = $event{'frontend transaction /report-crash'} // {};
  is $error->{contexts}{trace}{trace_id},
    $page->{contexts}{trace}{trace_id},
    'in the trace of the frontend request';
};

# Spans arrive one by one (span v2), searchable in the spans dataset: the
# root span of the order page carries the run's tag as an attribute, its
# children belong to it as their segment, and the backend's root span
# continues the frontend's call
subtest 'streamed spans of the order page' => sub {
  my ($root) = grep { ($_->{transaction} // '') eq 'GET /orders/:id' } explore(
    spans => "e2e_run:$run is_transaction:true server.address:frontend",
    1,
    qw(id trace transaction span.op span.status span.status_code),
  );
  return fail 'no root span of the order page' if !$root;
  is_deeply [$root->@{qw(span.op span.status span.status_code)}],
    ['http.server', 'ok', '200'],
    'root span of the request, with the status code Insights reads';

  my @spans = explore(spans => "trace:$root->{trace}", 5, qw(
    id parent_span span.op span.description transaction transaction.span_id
    is_transaction span.status_code span.domain
  ));
  my @children = grep {
    ($_->{'transaction.span_id'} // '') eq $root->{id} && !$_->{is_transaction}
  } @spans;
  ok(
    (grep { ($_->{'span.op'} // '') eq 'db' } @children),
    'spans of the queries, in the segment of the request',
  );
  ok !grep({ ($_->{transaction} // '') ne $root->{transaction} } @children),
    'the children carry the name of their segment';

  my ($call) = grep {
    ($_->{'span.description'} // '') eq 'GET http://backend:5000/prices/1'
  } @children;
  is $call && $call->{'span.status_code'},
    '200',
    'status code of the call, as the Outbound API Requests insight reads it';

  # The Table column of the Queries insight, not the host
  my %domain = map {
    ($_->{'span.description'} =~ /\A(\w+)/ => $_->{'span.domain'})
  }
    grep {
      ($_->{'span.op'} // '') eq 'db' &&
        ($_->{'span.description'} // '') =~ /\A(?:SELECT o\.|UPDATE)/
    }
    @children;
  is_deeply \%domain,
    { SELECT => ',customers,orders,', UPDATE => ',orders,' },
    'tables of the queries as domain';

  my ($prices) = grep {
    $_->{is_transaction} && ($_->{transaction} // '') =~ m{/prices/}
  } @spans;
  is $prices && $prices->{parent_span},
    $call && $call->{id},
    'the root span of the backend continues the call';
};

done_testing;

# An error of its session: an event of type error at level error or fatal.
# Messages never count (https://develop.sentry.dev/sdk/telemetry/sessions/,
# since 1.7.0), but one with attach_stacktrace is of type error by its
# synthetic exception, e.g. the warning of the stock alert. Its level tells
# it apart; Sentry's search has no field for synthetic exceptions. Client
# errors (see is_client_error) count, too: the checkout and the report
# whose call failed have no other.
sub is_session_error($row) {
  return (
    (any { $row->{'event.type'} eq $_ } qw(error client_error)) &&
    any { ($row->{level} // '') eq $_ } qw(error fatal)
  );
}

# The session of an event: its request or run, by service, trace and root
# span. A session with several errors (the application's and that of a
# failed call) errs once.
sub session_of($row) {
  return join ' ', map { $_ // '' } $row->@{qw(server_name trace transaction)};
}

# The error the SDK captures for a failed outgoing request, as type
# "client_error": apart from the application's own error of the request
sub is_client_error($row) {
  my $types = $row->{'error.type'} // [];
  return $row->{'event.type'} eq 'error' && any {
    defined && ($_ eq 'HTTPClientError' || $_ eq 'GraphQLClientError')
  } ref $types ? $types->@* : $types;
}

# The events (errors, messages, feedback) and root spans of @expected found
# until WAIT_SENTRY, by "service type path": root spans as "transaction"
sub wait_for_events() {
  my $deadline = time + WAIT_SENTRY;
  my $events = join '&',
    "project=$project_id",
    'statsPeriod=1h',
    'per_page=100',
    "query=e2e_run:$run",
    map { "field=$_" } qw(
      id event.type error.type trace transaction url server_name product_kind
      level
    );
  my $roots = $http->www_form_urlencode({
    project => $project_id,
    statsPeriod => '1h',
    per_page => 100,
    dataset => 'spans',
    query => "e2e_run:$run is_transaction:true",
    field => [qw(id trace transaction url.full server.address product_kind)],
  });
  my (%found, %root_of);
  while (1) {
    my %ids;
    my @rows = (
      api_rows("organizations/$org/events/?$events"),
      map {
        +{
          $_->%*,
          'event.type' => 'transaction',
          server_name => $_->{'server.address'},
          url => $_->{'url.full'},
        }
      } api_rows("organizations/$org/events/?$roots"),
    );
    for my $row (@rows) {
      $row->{'event.type'} = 'client_error' if is_client_error($row);
      $ids{"$row->{server_name} $row->{'event.type'}"}{$row->{id}} = 1;
      $session_errors{session_of($row)} = 1 if is_session_error($row);
      for my $expected (@expected) {
        my ($service, $type, $path) = $expected->@*;
        next
          if $row->{'event.type'} ne $type ||
            ($row->{server_name} // '') ne $service ||
            index(
              join(
                ' ',
                map { $_ // '' } $row->@{qw(transaction url product_kind)},
              ),
              $path,
            ) < 0;
        $found{"$service $type $path"} //= $row->{id};
        $root_of{$row->{id}} = $row if $type eq 'transaction';
        $ids{"$service $type $path"}{$row->{id}} = 1;
      }
    }
    %count = map { ($_ => scalar keys $ids{$_}->%*) } keys %ids;
    last if keys %found == @expected || time > $deadline;
    sleep POLL_SECONDS;
  }
  return map {
    my $id = $found{$_};
    (
      $_ => $root_of{$id}
        ? segment($root_of{$id})
        : api("projects/$org/$project/events/$id/"),
    );
  } keys %found;
}

# All attributes of a span as stored, by name and as their type: the API
# names numbers of custom attributes tags[name,number] and gives integers
# as strings
sub span_attributes($trace_id, $span_id) {
  my $item = api(
    "projects/$org/$project/trace-items/$span_id/?trace_id=$trace_id&item_type=spans",
  );
  return {
    map {
      my $name = $_->{name} =~ s/\Atags\[(.+),\w+\]\z/$1/r;
      my $value = $_->{value};
      $value = 0 + $value
        if defined $value && ($_->{type} eq 'int' || $_->{type} eq 'float');
      ($name => $value);
    } $item->{attributes}->@*,
  };
}

# A root span and the spans of its segment (span streaming) in the shape
# of the transaction events the checks were written for: contexts.trace,
# tags, the request entry and the spans with their attributes as data
sub segment($root) {
  my $parameters = $http->www_form_urlencode({
    project => $project_id,
    statsPeriod => '1h',
    per_page => 100,
    dataset => 'spans',
    query => "trace:$root->{trace} transaction.span_id:$root->{id}",
    field => [qw(
      id parent_span is_transaction precise.start_ts precise.finish_ts
    )],
  });
  my @spans = map {
    my $data = span_attributes($root->{trace}, $_->{id});
    +{
      span_id => $_->{id},
      parent_span_id => $_->{parent_span},
      is_segment => $_->{is_transaction},
      op => $data->{'span.op'},
      # The name sent: Sentry derives span.description from it for some
      # ops (e.g. the URL of an HTTP call)
      description => $data->{'span.name'},
      status => $data->{'span.status'},
      origin => $data->{origin},
      start_timestamp => $_->{'precise.start_ts'},
      timestamp => $_->{'precise.finish_ts'},
      data => $data,
    };
  }
    sort { $a->{'precise.start_ts'} <=> $b->{'precise.start_ts'} }
    api_rows("organizations/$org/events/?$parameters");
  my ($top) = grep { $_->{is_segment} } @spans or return undef;
  my $data = $top->{data};
  return {
    id => $top->{span_id},
    title => $root->{transaction},
    transaction => $root->{transaction},
    startTimestamp => $top->{start_timestamp},
    endTimestamp => $top->{timestamp},
    errors => [],
    contexts => {
      trace => {
        trace_id => $root->{trace},
        span_id => $top->{span_id},
        parent_span_id => $top->{parent_span_id},
        $top->%{qw(op status origin data)},
      },
    },
    tags => [
      map { +{ key => $_, value => $data->{$_} } }
        grep { !/[.:]/ }
        sort keys $data->%*,
    ],
    entries => [
      { type => 'spans', data => [grep { !$_->{is_segment} } @spans] },
      {
        type => 'request',
        data => {
          url => $data->{'url.full'},
          method => $data->{'http.request.method'},
        },
      },
    ],
  };
}

# Seconds a call took beyond the transaction it called
sub overhead($span, $transaction) {
  return 9 ** 9 if !$span; # fails any check
  return (
    ($span->{timestamp} - $span->{start_timestamp}) -
    ($transaction->{endTimestamp} - $transaction->{startTimestamp})
  );
}

# Rows of a dataset of the Explore views (logs, tracemetrics): Sentry
# stores them later than the events, so it waits for at least $min
sub explore($dataset, $query, $min, @fields) {
  my $parameters = $http->www_form_urlencode({
    project => $project_id,
    statsPeriod => '1h',
    per_page => 100,
    dataset => $dataset,
    query => $query,
    field => \@fields,
  });
  my $deadline = time + WAIT_SENTRY;
  while (1) {
    my @rows = map {
      my $row = $_;
      +{ map { ($_ => $row->{$_}) } @fields };
    } api("organizations/$org/events/?$parameters")->{data}->@*;
    return @rows if @rows >= $min || time > $deadline;
    sleep POLL_SECONDS;
  }
}

sub without_timestamps($log) {
  my %log = $log->%*;
  delete @log{+LOG_TIMESTAMPS};
  return \%log;
}

# Whether Sentry received the log soon after it was logged, i.e. it was not
# kept until the process exited
sub sent_within($log) {
  my ($observed, $logged) = $log->@{+LOG_TIMESTAMPS};
  return (
    defined $observed &&
    defined $logged &&
    ($observed - $logged) / 1e9 <= SENT_WITHIN
  );
}

# "name mimetype" of the attachments of an event, once Sentry has stored $min
sub attachments($event_id, $min) {
  my $deadline = time + WAIT_SENTRY;
  while (1) {
    my @attachments =
      api("projects/$org/$project/events/$event_id/attachments/")->@*;
    return sort { $a->[0] cmp $b->[0] }
      map { [$_->{name}, $_->{mimetype}] }
      @attachments
      if @attachments >= $min || time > $deadline;
    sleep POLL_SECONDS;
  }
}

# The feedback of the run, which Sentry keeps as an issue of its own
sub feedback_event() {
  my $query = $http->www_form_urlencode({
    project => $project_id,
    statsPeriod => '1h',
    query => "issue.category:feedback e2e_run:$run",
  });
  my $deadline = time + WAIT_SENTRY;
  until (time > $deadline) {
    my ($issue) = api("organizations/$org/issues/?$query")->@*;
    return api("organizations/$org/issues/$issue->{id}/events/latest/")
      if $issue;
    sleep POLL_SECONDS;
  }
  return undef;
}

# "service pid command" => sockets to Sentry, of the processes of every
# service that sends
sub sentry_connections() {
  my %connections;
  for my $service (SENDERS) {
    open my $output, '-|', @compose, qw(exec -T), $service, qw(
      perl /app/sentry-connections.pl
    ) or die "$service: $!\n";
    while (my $line = <$output>) {
      chomp $line;
      my ($pid, $count, $command) = $line =~ /\A(\d+) (\d+) (.*)\z/ or next;
      $connections{"$service $pid $command"} = $count;
    }
  }
  return %connections;
}

# Sessions of a release by status, as Sentry counts them
sub sessions($release) {
  my $query = $http->www_form_urlencode({
    project => $project_id,
    statsPeriod => '1h',
    interval => '1h',
    field => 'sum(session)',
    groupBy => 'session.status',
    query => "release:$release",
  });
  return (
    (map { ($_ => 0) } qw(healthy errored unhandled crashed abnormal)),
    map { ($_->{by}{'session.status'} => $_->{totals}{'sum(session)'}) } api(
      "organizations/$org/sessions/?$query",
    )->{groups}->@*,
  );
}

# Seconds since the epoch of an ISO 8601 time as Sentry gives it (UTC)
# A URL as Sentry stores it in url.full of a span: Relay replaces IP
# addresses
sub stored_url($url) {
  return $url =~ s{\A(\w+://)\d+\.\d+\.\d+\.\d+(?=[:/])}{$1\[ip\]}r;
}

sub iso_time($string) {
  my @time = $string =~ /\A(\d+)-(\d+)-(\d+)T(\d+):(\d+):(\d+)/ or return 0;
  return Time::Local::timegm(@time[5, 4, 3, 2], $time[1] - 1, $time[0]);
}

sub tag($event, $key) {
  my $tag = first { $_->{key} eq $key } ($event->{tags} // [])->@*;
  return $tag && $tag->{value};
}

# hypnotoad run to deploy again or to stop the server: under a release of
# its own, so that what it sends stays apart from the requests' sessions
# What the SDKs reported as dropped since the run started, for a missing
# event: a network error to Sentry is no loss of the SDK's making. Of the
# project, so runs at the same time count as well.
sub diag_discards() {
  my $query = $http->www_form_urlencode({
    project => $project_id,
    field => 'sum(quantity)',
    interval => '1m',
    groupBy => [qw(outcome reason category)],
    start => utc_time($run_started - 60),
    end => utc_time(time + 60),
  });
  my @discards = map {
    "$_->{by}{category} $_->{by}{reason}: $_->{totals}{'sum(quantity)'}"
  }
    grep { $_->{by}{outcome} eq 'client_discard' }
    api("organizations/$org/stats_v2/?$query")->{groups}->@*;
  diag 'dropped by the SDKs meanwhile: ' .
    (@discards ? join(', ', sort @discards) : 'nothing');
  return;
}

sub utc_time($epoch) {
  POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime $epoch);
}

sub hypnotoad_control() {
  (-e => "SENTRY_RELEASE=$ENV{SENTRY_RELEASE}-control");
}

# hypnotoad -s only signals the manager. Stopping the container right after
# would kill its processes while they send at exit: tini ends with the
# command it runs, not with hypnotoad, which daemonized. The manager exits
# after its workers; its pid file goes before it sends, so it is read first.
sub stop_hypnotoad() {
  my @in_container = (@compose, qw(exec -T hypnotoad));
  open my $pid_file, '-|', @in_container, qw(cat /tmp/hypnotoad.pid) or
    die "hypnotoad pid: $!\n";
  chomp(my $pid = <$pid_file> // '');
  close $pid_file;
  system(@compose, qw(exec -T), hypnotoad_control(), qw(
    hypnotoad hypnotoad -s frontend.pl
  )) == 0 or diag 'hypnotoad did not stop';
  return diag 'no pid of hypnotoad' if $pid !~ /\A[0-9]+\z/;
  system(
    @in_container,
    qw(perl -e),
    'for (1 .. 300) { kill(0, $ARGV[0]) or exit 0; select undef, undef, undef, 0.1 } exit 1',
    $pid,
  ) == 0 or diag "hypnotoad $pid did not exit";
  return;
}

# Deploys hypnotoad again while a request is in flight: the old workers
# finish it, new ones take over
sub hot_deployment() {
  my $pid = fork // die "fork: $!";
  if (!$pid) {
    my $ok = request('/hot/slow')->{status} == 200;
    POSIX::_exit($ok ? 0 : 1); # no END blocks: they stop the services
  }
  sleep 0.5;
  system(@compose, qw(exec -T), hypnotoad_control(), qw(
    hypnotoad hypnotoad frontend.pl
  )) == 0 or diag 'hot deployment failed';
  waitpid $pid, 0;
  is $? >> 8, 0, 'request in flight during the hot deployment';
  sleep 3; # until the new workers serve
  return;
}

sub entry($event, $type) {
  return undef if !$event;
  my $entry = first { $_->{type} eq $type } $event->{entries}->@*;
  return $entry && $entry->{data};
}

# Spans of the statements an event ran, without connecting
sub queries($event) {
  return grep { ($_->{description} // '') ne 'connect' } spans(
    $event,
    op => 'db',
  );
}

sub frames($event) {
  my $exception = entry($event, 'exception') or return;
  return ($exception->{values}[-1]{stacktrace}{frames} // [])->@*;
}

# The spans below the root span as nested list of "op description" and
# " [error]" for failed ones, in the order started, without connecting (once per process)
sub span_tree($event) {
  my %children;
  push $children{$_->{parent_span_id}}->@*, $_ for grep {
    $_->{description} ne 'connect'
  } (entry($event, 'spans') // [])->@*;
  my $tree;
  $tree = sub ($id) {
    return [
      map {
        my $line =
          "$_->{op} " .
          ($_->{description} =~ s/\s+/ /gr) .
          (($_->{status} // '') eq 'error' ? ' [error]' : '');
        my $below = $tree->($_->{span_id});
        ($line, @$below ? $below : ());
      }
        sort { $a->{start_timestamp} <=> $b->{start_timestamp} }
        ($children{$id} // [])->@*,
    ];
  };
  return $event ? $tree->($event->{contexts}{trace}{span_id}) : undef;
}

sub spans($event, %match) {
  return grep {
    my $span = $_;
    !grep { ($span->{$_} // '') ne $match{$_} } keys %match;
  } (entry($event, 'spans') // [])->@*;
}

# "op description" of the cache, Redis and Template Toolkit spans, sorted
sub cache_spans($event) {
  return sort map { "$_->{op} $_->{description}" }
    grep {
      $_->{op} =~ /\Acache\./ ||
        $_->{op} eq 'db.query' &&
          ($_->{data}{'db.system.name'} // '') eq 'redis' ||
        $_->{op} eq 'template.render' && $_->{description} =~ /\.tt\z/
    }
    (entry($event, 'spans') // [])->@*;
}
