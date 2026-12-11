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

# Two services in one process: the frontend calls the backend over HTTP.
# The backend takes the frontend's DSC only with a key Relay would take.
my $transport = Sentry::Transport::Memory->new;
Sentry::SDK->init({
  dsn       => 'https://' . ('frontend' x 4) . '@o42.ingest.example.com/1',
  transport => $transport,
  release   => '1.0',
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
$frontend->routes->get(
  '/ignored/*target' => sub ($c) {
    Sentry::SDK->ignore_current_request;
    my $res = $backend_ua->get('/' . $c->stash('target'))->result;
    $c->render(text => $res->code);
  }
);

# The root spans and errors sent, by the path of their request, and all
# spans
sub sent () {
  my %sent = (spans => []);
  for my $envelope ($transport->envelopes->@*) {
    my ($item) = $envelope->items->@*;
    if ($item->type eq 'span') {
      for my $span ($item->payload->{items}->@*) {
        push $sent{spans}->@*, $span;
        my $url = $span->{attributes}{'url.full'} or next;
        my ($path) = $url->{value} =~ m{\Ahttps?://[^/]+(/[^/?]*)};
        $sent{$path}{span} = { span => $span, envelope => $envelope }
          if $span->{is_segment};
      }
      next;
    }
    my $event = $item->payload;
    my ($path) = $event->{request}{url} =~ m{\Ahttps?://[^/]+(/[^/?]*)};
    $sent{$path}{ $item->type } = { event => $event, envelope => $envelope };
  }
  return \%sent;
}

# The frontend's span ends once the response is out, i.e. after the test's
# user agent has got it
sub request ($path) {
  my $t = Test::Mojo->new($frontend)->get_ok($path);

  my $loop = $t->ua->ioloop;
  my $timed_out;
  my $timer = $loop->timer(5 => sub { $timed_out = 1 });
  $loop->one_tick while !$timed_out && !sent()->{'/frontend'}{span};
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
      my $frontend = $sent->{'/frontend'}{span};
      my $backend  = $sent->{'/backend'}{span};
      my ($client_span)
      = grep { $_->{attributes}{'sentry.op'}{value} eq 'http.client' }
      $sent->{spans}->@*;

      is_deeply [
        $backend->{span}{trace_id},
        $backend->{span}{parent_span_id},
        $backend->{envelope}->headers->{trace},
        $frontend->{envelope}->headers->{trace}{transaction},
      ],
      [
        $frontend->{span}{trace_id},             $client_span->{span_id},
        $frontend->{envelope}->headers->{trace}, $frontend->{span}{name},
      ];
    };

  it 'links the errors of the backend to the trace' => sub {
    my $sent     = request('/frontend/backend-dies');
    my $frontend = $sent->{'/frontend'}{span};
    my $backend  = $sent->{'/backend-dies'}{span}{span};
    my $error    = $sent->{'/backend-dies'}{event};

    is_deeply [
      $error->{event}{contexts}{trace}{trace_id},
      $error->{event}{contexts}{trace}{span_id},
      $error->{envelope}->headers->{trace}
      ],
      [
        $frontend->{span}{trace_id}, $backend->{span_id},
        $frontend->{envelope}->headers->{trace}
      ];
  };

  # Spans of the backend would have no parent in Sentry
  it 'is not recorded by the backend once the frontend ignored its request' =>
    sub {
      Test::Mojo->new($frontend)->get_ok('/ignored/backend');
      Sentry::SDK->flush;

      is_deeply [
        [map { $_->{name} } $transport->spans->@*],
        [
          sort { $a->{reason} cmp $b->{reason} }
          $transport->discarded_events->@*
        ],
      ],
      [
        [],
        [
          { reason => 'ignored', category => 'span', quantity => 2 },

          # The test's own request, outside of any span
          { reason => 'no_parent_span', category => 'span', quantity => 1 },
          { reason => 'sample_rate',    category => 'span', quantity => 1 },
        ]
      ];
    };
};

runtests;
