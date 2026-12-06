use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::NeedsMojolicious;

use Local::Cookbook qw(mojo_app request_error_event);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;
use Test::Mojo;

describe 'Recipe: mask your own personal data' => sub {
  it 'filters the parameter and the numbers in error messages' => sub {
    eval recipe('mask-personal-data') . "\n;1" or die $@;
    my $sentry = Sentry::Test->start;
    my $app    = mojo_app();
    $app->routes->get(
      '/orders' => sub ($c) {
        my $customer = $c->param('customer_no');
        die "No orders of customer $customer\n";
      }
    );

    Test::Mojo->new($app)
      ->get_ok('/orders?customer_no=C-1234567&page=2')
      ->status_is(500);

    is_matching $sentry->events,
      [
        request_error_event(
          GET => '/orders',
          'No orders of customer C-[Filtered]',
          request =>
          { query_string => { customer_no => '[Filtered]', page => 2 } },
        ),
      ];
  };
};

runtests;
