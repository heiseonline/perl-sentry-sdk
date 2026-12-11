use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

use Local::NeedsMojolicious;
use Local::Scopes qw(fresh_scopes);

use Mojolicious;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;
use Test::Mojo;

# Like applications initializing in startup, through the plugin, or only
# when a server starts, e.g. to know the port it listens on
sub app_initializing ($where) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  my %options = (
    dsn                => 'https://key@example.com/1',
    release            => "app\@$where",
    traces_sample_rate => 0,
  );
  if ($where eq 'startup') {
    $app->plugin(SentrySDK => \%options);
  } else {
    $app->plugin('SentrySDK');
    $app->hook(before_server_start => sub (@) { Sentry::SDK->init(\%options) });
  }
  $app->routes->get('/fails' => sub ($c) { die "Something failed\n" });
  return $app;
}

sub summary ($sentry) {
  return {
    events => [
      map { [$_->{release}, thrown_exception($_)->{value}] }
        $sentry->events->@*
    ],
    root_spans => [map { $_->{name} } $sentry->root_spans->@*],
  };
}

describe 'Sentry::Test with Test::Mojo' => sub {
  # Off, and nothing forced by an example before
  before each => sub {
    Sentry::SDK->init({ dsn => '' });
    Sentry::Test->stop;
    fresh_scopes();
  };

  after all => sub {
    Sentry::Test->stop;
  };

  it 'captures for an application initializing in a server hook' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $t      = Test::Mojo->new(app_initializing('server'));
    $t->get_ok('/fails')->status_is(500);

    is_deeply summary($sentry),
      {
        events     => [['app@server', 'Something failed']],
        root_spans => ['GET /fails'],
      };
  };

  it 'captures for an application initialized before' => sub {
    my $t      = Test::Mojo->new(app_initializing('startup'));
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    $t->get_ok('/fails')->status_is(500);

    is_deeply summary($sentry),
      {
        events     => [['app@startup', 'Something failed']],
        root_spans => ['GET /fails'],
      };
  };
};

runtests;
