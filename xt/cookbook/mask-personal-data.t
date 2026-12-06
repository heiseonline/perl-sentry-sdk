use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::NeedsMojolicious;

use Local::Cookbook        qw(mojo_app request_error_event);
use Local::Match           qw(is_matching);
use Local::Recipe          qw(recipe);
use Sentry::Internal::JSON qw(encode_json);
use Sentry::SDK;
use Sentry::Test;
use Test::Mojo;

describe 'Recipe: mask your own personal data' => sub {
  it 'filters the parameter and the numbers in error messages' => sub {
    eval recipe('mask-personal-data') . "\n;1" or die $@;
    my $sentry = Sentry::Test->start;
    # Not literally in this file: it is the source context of the stack trace
    my $customer_no = "C-" . (1_234_000 + 567);
    my $app         = mojo_app();
    $app->routes->get(
      '/orders' => sub ($c) {
        my $customer_no = $c->param('customer_no');
        die "No orders of customer $customer_no\n";
      }
    );

    Test::Mojo->new($app)
      ->get_ok("/orders?customer_no=$customer_no&page=2")
      ->status_is(500);

    unlike encode_json($sentry->events), qr/\Q$customer_no/,
      'the number is nowhere, also not in local variables';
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
