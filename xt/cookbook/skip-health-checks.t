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

describe "Recipe: don't trace health checks, bots and static files" => sub {
  it 'traces the other requests at the configured rate' => sub {
    eval recipe('skip-health-checks') . "\n;1" or die $@;
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $app    = mojo_app();
    $app->routes->any($_ => sub ($c) { $c->render(text => 'ok') })
      for '/health', '/status.txt', '/orders', '/app.css';
    $app->routes->get('/old' => sub ($c) { $c->redirect_to('/orders') });
    my $t = Test::Mojo->new($app);

    $t->get_ok('/health')->status_is(200);
    $t->get_ok('/status.txt')->status_is(200);
    $t->get_ok('/app.css')->status_is(200);
    $t->get_ok('/orders' => { 'User-Agent' => 'Googlebot/2.1' })
      ->status_is(200);
    $t->get_ok('/missing')->status_is(404);
    $t->get_ok('/old')->status_is(302);
    $t->options_ok('/orders')->status_is(200);
    $t->get_ok('/orders')->status_is(200);

    is_matching $sentry->root_spans, [request_root_span('GET /orders')];
  };
};

runtests;
