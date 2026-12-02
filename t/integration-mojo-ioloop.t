use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8, see t/cgi-application-plugin-sentry.t
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Mojo::IOLoop;
use Time::HiRes qw(time);
use Mojo::Promise;
use Mojo::UserAgent;
use Mojolicious::Lite ();
use Sentry::Client;
use Sentry::Integration::MojoIOLoop;
use Sentry::Scope;
use Test::Spec;

my $integration = Sentry::Integration::MojoIOLoop->new;
$integration->setup_once(sub { });

# The tag "unit" of the isolation scope in effect, e.g. in a callback
sub unit () { Sentry::Scope->get_isolation_scope->tags->{unit} // 'process' }

# Registers $count callbacks via $register inside a unit of work and returns
# the units they ran in, and the one in effect afterwards
sub seen_by_callbacks ($count, $register) {
  my @seen;
  my $record = sub (@) { push @seen, unit };
  Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => 'registered');
    $register->($record);
  });

  # Wakes the loop up in any case
  my $deadline = time + 5;
  my $timeout  = Mojo::IOLoop->timer(5 => sub { });
  Mojo::IOLoop->one_tick while @seen < $count && time < $deadline;
  Mojo::IOLoop->remove($timeout);
  return [@seen, unit];
}

describe 'Sentry::Integration::MojoIOLoop' => sub {
  before each => sub {
    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { integrations => [$integration] }));
  };

  after each => sub {
    Sentry::Scope->_reset;
  };

  describe 'runs callbacks in the scopes they were registered in:' => sub {
    it 'then, catch and finally of promises' => sub {
      is_deeply seen_by_callbacks(
        4,
        sub ($record) {
          my $resolved = Mojo::Promise->new;
          my $rejected = Mojo::Promise->new;
          $resolved->then($record)->finally($record);
          $rejected->catch($record);
          $rejected->then(undef, $record);
          Mojo::IOLoop->next_tick(sub {
            Sentry::Scope->use_scopes(Sentry::Scope->new, Sentry::Scope->new,
              sub { $resolved->resolve; $rejected->reject('no') });
          });
        }
        ),
        [('registered') x 4, 'process'];
    };

    it 'timers, recurring timers and next ticks of the loop' => sub {
      my $loop = Mojo::IOLoop->singleton;
      is_deeply seen_by_callbacks(
        5,
        sub ($record) {
          Mojo::IOLoop->timer(0 => $record);
          $loop->timer(0 => $record);
          Mojo::IOLoop->next_tick($record);
          $loop->next_tick($record);
          my $id;
          $id = Mojo::IOLoop->recurring(
            0 => sub { $record->(); Mojo::IOLoop->remove($id) });
        }
        ),
        [('registered') x 5, 'process'];
    };

    it 'callbacks of non-blocking requests' => sub {
      my $app = Mojolicious::Lite->new;
      $app->log->level('fatal');
      $app->routes->get('/' => sub ($c) { $c->render(text => 'ok') });
      my $ua = Mojo::UserAgent->new;
      $ua->server->app($app);

      is_deeply seen_by_callbacks(
        1,
        sub ($record) {
          $ua->get('/' => $record);
        }
        ),
        ['registered', 'process'];
    };
  };

  it 'keeps data set in a callback in the scopes of its unit of work' => sub {
    my $isolation;
    Sentry::Scope->with_isolation_scope(sub ($scope) {
      $isolation = $scope;
      Mojo::IOLoop->timer(
        0 => sub {
          Sentry::Scope->get_isolation_scope->set_user({
            id => 'in callback' });
        }
      );
    });
    Mojo::IOLoop->one_tick;

    is_deeply [$isolation->user, Sentry::Scope->get_isolation_scope->user],
      [{ id => 'in callback' }, undef];
  };

  it 'restores the scopes when a callback dies' => sub {
    my $process = Sentry::Scope->get_isolation_scope;
    my $error;
    Sentry::Scope->with_isolation_scope(sub ($) {
      Mojo::Promise->resolve->then(sub { die "in callback\n" })
        ->catch(sub ($e) {
          $error = $e;
        });
    });
    Mojo::IOLoop->one_tick for 1 .. 3;

    is_deeply [$error, Sentry::Scope->get_isolation_scope == $process],
      ["in callback\n", 1];
  };

  it 'passes arguments and results of callbacks' => sub {
    my @results;
    Mojo::Promise->resolve(1, 2)->then(sub (@args) {
      return map { $_ * 2 } @args;
    })->then(sub (@args) {
      @results = @args;
    });
    Mojo::IOLoop->one_tick for 1 .. 3;

    is_deeply \@results, [2, 4];
  };

  it 'leaves callbacks alone with async_context disabled' => sub {
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        integrations =>
          [Sentry::Integration::MojoIOLoop->new(async_context => 0)]
      }
    ));

    is_deeply seen_by_callbacks(
      1,
      sub ($record) {
        Mojo::IOLoop->next_tick($record);
      }
      ),
      ['process', 'process'];
  };

  it 'leaves callbacks alone when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { default_integrations => 0 }));

    is_deeply seen_by_callbacks(
      1,
      sub ($record) {
        Mojo::IOLoop->next_tick($record);
      }
      ),
      ['process', 'process'];
  };

  it 'resumes async subs in their scopes' => sub {
    return pass 'needs Future::AsyncAwait and Mojolicious 9'
      unless Mojo::Promise->can('AWAIT_ON_READY')
      && eval { require Future::AsyncAwait; 1 };

    my $async = eval <<'PERL' or die $@;
      use Future::AsyncAwait;
      async sub ($promise, $record) { await $promise; $record->() }
PERL
    my $promise = Mojo::Promise->new;
    is_deeply seen_by_callbacks(
      1,
      sub ($record) {
        $async->($promise, $record);
        Mojo::IOLoop->next_tick(sub {
          Sentry::Scope->use_scopes(Sentry::Scope->new, Sentry::Scope->new,
            sub { $promise->resolve });
        });
      }
      ),
      ['registered', 'process'];
  };
};

runtests;
