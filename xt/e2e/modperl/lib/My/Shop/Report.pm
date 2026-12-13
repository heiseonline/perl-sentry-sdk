# CGI::Application under ModPerl::Registry, without the SDK's plugin: the
# mod_perl integration covers it. Reads MySQL, Memcached and Redis and calls
# the backend with LWP::UserAgent.
package My::Shop::Report;

use strict;
use warnings;
use parent 'CGI::Application';

use Cache::Memcached;
use DBI;
use LWP::UserAgent;
use Redis;

sub setup {
  my ($self) = @_;
  $self->start_mode('report');
  $self->mode_param('rm');
  $self->run_modes(report => 'report', crash => 'crash');
  Sentry::SDK->set_tag(e2e_run => $ENV{HTTP_X_E2E_RUN}) if $ENV{HTTP_X_E2E_RUN};
  Sentry::SDK->set_attributes({ e2e_run => $ENV{HTTP_X_E2E_RUN} })
    if $ENV{HTTP_X_E2E_RUN};
}

sub report {
  my ($self) = @_;
  my $id = $self->query->param('id') // 1;

  my $dbh = DBI->connect_cached(
    'dbi:mysql:database=shop;host=mysql',
    'shop',
    'shop',
    { RaiseError => 1 },
  );
  my $items = $dbh->selectrow_array(
    'SELECT SUM(quantity) FROM order_lines WHERE order_id = ?',
    undef,
    $id,
  );

  my $memcached = Cache::Memcached->new({ servers => ['memcached:11211'] });
  $memcached->set("report:$id", $items, 600)
    if !defined $memcached->get("report:$id");

  my $views = Redis->new(server => 'redis:6379')->incr("report:views:$id");

  my $discounts = LWP::UserAgent->new(timeout => 5)->get(
    "http://backend:5000/discounts/$id",
    'X-E2E-Run' => $ENV{HTTP_X_E2E_RUN} // '',
  );
  die 'discounts: ' . $discounts->status_line . "\n"
    unless $discounts->is_success;

  return (
    "<p>Order $id: $items items, $views views, discounts " .
    $discounts->decoded_content .
    '</p>'
  );
}

sub crash {
  die "report generator failed\n";
}

1;
