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

describe 'Recipe: attach the user and the tenant to every error' => sub {
  it 'sets them for the requests of a logged-in user only' => sub {
    my $sentry = Sentry::Test->start;
    my $app    = mojo_app();
    eval recipe('user-and-tenant') . "\n;1" or die $@;
    $app->routes->get(
      '/login' => sub ($c) {
        $c->session(user => { id => 42, tenant => 'acme' });
        $c->render(text => 'welcome');
      }
    );
    $app->routes->get('/fails' => sub ($c) { die "Something failed\n" });

    my $t = Test::Mojo->new($app);
    $t->get_ok('/fails')->status_is(500);
    $t->get_ok('/login')->status_is(200);
    $t->get_ok('/fails')->status_is(500);
    $t->reset_session->get_ok('/fails')->status_is(500);

    is_matching $sentry->events,
      [
        request_error_event(GET => '/fails', 'Something failed'),
        request_error_event(
          GET => '/fails',
          'Something failed',
          tags => { tenant => 'acme' },
          user => { id     => 42 },
        ),
        request_error_event(GET => '/fails', 'Something failed'),
      ];
  };
};

runtests;
