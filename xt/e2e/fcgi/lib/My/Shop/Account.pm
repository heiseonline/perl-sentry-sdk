# CGI::Application under FastCGI that initializes the SDK through its plugin
# at the first request, as applications sharing a base class do. Reads
# MySQL, Memcached and Redis, renders with Template Toolkit and calls the
# Mojolicious frontend with LWP::UserAgent.
package My::Shop::Account;

use strict;
use warnings;
use feature 'state';
use parent 'CGI::Application';

use CGI::Application::Plugin::Sentry;
use DBI;
use JSON::PP ();
use LWP::UserAgent;
use My::Shop::Cache;
use Redis;
use Sentry::SDK;
use Template;

my $frontend = 'http://web';

# Read once, as applications read their configuration: during a FastCGI
# request %ENV holds the request's variables, not the service's
my %sentry = (
  dsn                => $ENV{SENTRY_DSN},
  release            => $ENV{SENTRY_RELEASE},
  environment        => $ENV{SENTRY_ENVIRONMENT},
  traces_sample_rate => 1,
);
my $template = Template->new(INCLUDE_PATH => '/app/fcgi/templates');

sub cgiapp_init {
  my ($self) = @_;
  $self->param(sentry_options => \%sentry);
}

sub setup {
  my ($self) = @_;
  $self->mode_param('rm');
  $self->run_modes(
    customer => 'customer',
    profile  => 'profile',
    redeem   => 'redeem',
    recycle  => 'recycle',
  );
}

sub cgiapp_prerun {
  my ($self) = @_;
  my $run = $self->query->http('X-E2E-Run');
  Sentry::SDK->set_tag(e2e_run => $run) if $run;
}

sub cache { state $cache = My::Shop::Cache->new('account') }
sub redis { state $redis = Redis->new(server => 'redis:6379') }

sub dbh {
  DBI->connect_cached('dbi:mysql:database=shop;host=mysql', 'shop', 'shop', { RaiseError => 1 });
}

sub frontend {
  my ($self, $path) = @_;
  return LWP::UserAgent->new(timeout => 5)
    ->get("$frontend$path", 'X-E2E-Run' => $self->query->http('X-E2E-Run') // '');
}

sub render {
  my ($self, $name, $vars) = @_;
  $template->process($name, $vars, \my $html) or die $template->error . "\n";
  return $html;
}

sub customer {
  my ($self) = @_;
  my $id       = $self->query->param('id');
  my $customer = $self->cache->get_or_create("customer:$id", 60, sub {
    $self->dbh->selectrow_hashref('SELECT id, name FROM customers WHERE id = ?', undef, $id)
      or die "no customer $id\n";
  });
  $self->redis->incr("customer:views:$id");
  my $loyalty = $self->frontend("/loyalty/$id");
  die 'loyalty: ' . $loyalty->status_line . "\n" unless $loyalty->is_success;
  return $self->render('customer.tt',
    { customer => $customer, loyalty => JSON::PP::decode_json($loyalty->content) });
}

sub profile {
  my ($self) = @_;
  my $id     = $self->query->param('id');
  my $orders = $self->dbh->selectall_arrayref(
    'SELECT id, total FROM orders WHERE customer_id = ? ORDER BY id', { Slice => {} }, $id);
  $self->redis->incr("profile:views:$id");
  my $recommendations = $self->cache->get_or_create("recommendations:$id", 60, sub {
    my $response = $self->frontend("/recommendations/$id");
    die 'recommendations: ' . $response->status_line . "\n" unless $response->is_success;
    JSON::PP::decode_json($response->content);
  });
  return $self->render('profile.tt', { orders => $orders, recommendations => $recommendations });
}

sub redeem {
  my ($self) = @_;
  my $voucher = $self->frontend('/vouchers/' . $self->query->param('code'));
  die 'voucher service: ' . $voucher->status_line . "\n" unless $voucher->is_success;
  return 'redeemed';
}

# As a process does that outgrew its memory limit
sub recycle {
  my ($self) = @_;
  $self->param(exit_after_request => 1);
  return 'bye';
}

1;
