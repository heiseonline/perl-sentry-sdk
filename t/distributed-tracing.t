use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Mojo::UserAgent;
use Mojolicious;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Transport::Memory;
use Test::Mojo;

# Two services in one process: the frontend calls the backend over HTTP
my $transport = Sentry::Transport::Memory->new;
Sentry::SDK->init({
  dsn                => 'https://public@o42.ingest.example.com/1',
  transport          => $transport,
  release            => '1.0',
  traces_sample_rate => 1,

  # Not the requests of the test, which would make it the head of the trace
  trace_propagation_targets => [qr{\A(?:\w+://[^/]+)?/backend}],
});

my $backend = Mojolicious->new;
$backend->log->level('fatal');

# Served in this process, in the middle of a request of the frontend: the
# scopes of a process of its own
$backend->hook(
  around_dispatch => sub ($next, $c) {
    Sentry::Scope->use_scopes(Sentry::Scope->new, Sentry::Scope->new, $next);
  }
);
$backend->plugin('SentrySDK');
$backend->routes->get('/backend'      => sub ($c) { $c->render(text => 'ok') });
$backend->routes->get('/backend-dies' => sub ($c) { die "backend failed\n" });

my $backend_ua = Mojo::UserAgent->new;
$backend_ua->server->app($backend);

my $frontend = Mojolicious->new;
$frontend->log->level('fatal');
$frontend->plugin('SentrySDK');
$frontend->routes->get(
  '/frontend/*target' => sub ($c) {
    my $res = $backend_ua->get('/' . $c->stash('target'))->result;
    $c->render(text => $res->code);
  }
);

# The transactions and errors sent, by the path of their request
sub sent () {
  my %sent;
  for my $envelope ($transport->envelopes->@*) {
    my ($item) = $envelope->items->@*;
    my $event  = $item->payload;
    my ($path) = $event->{request}{url} =~ m{\Ahttps?://[^/]+(/[^/?]*)};
    $sent{$path}{ $item->type } = { event => $event, envelope => $envelope };
  }
  return \%sent;
}

# The frontend's transaction ends once the response is out, i.e. after the
# test's user agent has got it
sub request ($path) {
  my $t = Test::Mojo->new($frontend)->get_ok($path);

  my $loop = $t->ua->ioloop;
  my $timed_out;
  my $timer = $loop->timer(5 => sub { $timed_out = 1 });
  $loop->one_tick while !$timed_out && !sent()->{'/frontend'}{transaction};
  $loop->remove($timer);
  return sent();
}

describe 'A trace across services' => sub {
  before each => sub {
    $transport->clear;
  };

  it 'is one trace, the backend continuing the request of the frontend' =>
    sub {
      my $sent     = request('/frontend/backend');
      my $frontend = $sent->{'/frontend'}{transaction};
      my $backend  = $sent->{'/backend'}{transaction};
      my ($client_span)
      = grep { $_->{op} eq 'http.client' } $frontend->{event}{spans}->@*;
      my ($frontend_trace, $backend_trace)
      = map { $_->{event}{contexts}{trace} } $frontend, $backend;

      is_deeply [
        $backend_trace->{trace_id},
        $backend_trace->{parent_span_id},
        $backend->{envelope}->headers->{trace},
        $frontend->{envelope}->headers->{trace}{transaction},
      ],
      [
        $frontend_trace->{trace_id},
        $client_span->{span_id},
        $frontend->{envelope}->headers->{trace},
        $frontend->{event}{transaction},
      ];
    };

  it 'links the errors of the backend to the trace' => sub {
    my $sent        = request('/frontend/backend-dies');
    my $frontend    = $sent->{'/frontend'}{transaction}{event};
    my $transaction = $sent->{'/backend-dies'}{transaction}{event};
    my $error       = $sent->{'/backend-dies'}{event};

    is_deeply [
      $error->{event}{contexts}{trace}{trace_id},
      $error->{event}{contexts}{trace}{span_id},
      $error->{envelope}->headers->{trace}
      ],
      [
        $frontend->{contexts}{trace}{trace_id},
        $transaction->{contexts}{trace}{span_id},
        $sent->{'/frontend'}{transaction}{envelope}->headers->{trace}
      ];
  };
};

runtests;
