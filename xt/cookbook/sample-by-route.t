use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use Local::NeedsMojolicious;

use Local::Cookbook qw(mojo_app request_root_span);
use Local::Match    qw(is_matching);
use Local::Recipe   qw(recipe);
use Sentry::SDK;
use Sentry::Test;
use Test::Mojo;

use constant TRACE_ID => '771a43a4192642f0b136d5159a501700';

# The headers of a caller whose trace has the random value $rand, with its
# sampling decision, if any ('1' or '0')
sub trace_headers ($rand, $sampled = undef) {
  return {
    'sentry-trace' => join('-', TRACE_ID, '1000000000000000', $sampled // ()),
    baggage => 'sentry-trace_id=' . TRACE_ID . ",sentry-sample_rand=$rand",
  };
}

describe 'Recipe: trace important routes more often than the rest' => sub {
  it 'samples by path, and keeps the decision of the caller' => sub {
    eval recipe('sample-by-route') . "\n;1" or die $@;
    # The test's own requests would carry its trace instead of the headers
    my $sentry = Sentry::Test->start(
      { disabled_integrations => ['Sentry::Integration::MojoUserAgent'] });
    my $app = mojo_app();
    $app->routes->get("/$_" => sub ($c) { $c->render(text => 'ok') })
      for qw(checkout search home);
    my $t = Test::Mojo->new($app);

    # Each with a random value just below its rate, then with one above
    $t->get_ok('/checkout' => trace_headers('0.999999'));
    $t->get_ok('/search'   => trace_headers('0.009'));
    $t->get_ok('/search'   => trace_headers('0.011'));
    $t->get_ok('/home'     => trace_headers('0.09'));
    $t->get_ok('/home'     => trace_headers('0.11'));

    # The caller's decision wins
    $t->get_ok('/checkout' => trace_headers('0.5', '0'));
    $t->get_ok('/home'     => trace_headers('0.5', '1'));

    is_matching $sentry->root_spans,
      [
        map { request_root_span($_, trace_id => TRACE_ID) } 'GET /checkout',
        'GET /search', 'GET /home', 'GET /home'
      ];
  };
};

runtests;
