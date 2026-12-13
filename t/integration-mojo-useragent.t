use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Fixture::MojoUserAgent ();
use Local::Capture qw(stderr_of);
use Local::Event qw(throw_frames);
use Local::HttpStatus qw(HTTP_CREATED);
use Local::Match qw(is_matching timestamp);
use Local::Recorded qw(
  attributes_of http_attributes sent_spans start_root_span
);
use Local::Options qw(with_options);
use Local::Scopes qw(fresh_scopes);
use Mojo::IOLoop;
use Mojo::UserAgent;
use Mojolicious;
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::MojoUserAgent;
use Sentry::Transport::Memory;
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Phases ();
use Sentry::Internal::Process ();

# The breadcrumb of a request to the application's own server (relative)
sub http_crumb(%data) {
  return {
    type => 'http',
    category => 'http',
    timestamp => timestamp(),
    level => 'info',
    data => {
      url => '/created',
      'http.request.method' => 'GET',
      'http.response.status_code' => HTTP_CREATED,
      'http.response.body.size' => 2,
      %data,
    },
  };
}

# The spans sent of the root span
sub children($root) {
  return [
    grep { ($_->{parent_span_id} // '') eq $root->span_id } sent_spans()->@*,
  ];
}

sub sent_headers($tx) {
  my $headers = $tx->req->headers->to_hash;
  delete $headers->@{qw(sentry-trace baggage traceparent)};
  return $headers->%*;
}

# The function and line of the fixture the event's stack is innermost at
sub sent_at($event) {
  my ($frame) = grep {
    ($_->{module} // '') =~ /\AFixture::/
  } reverse throw_frames($event)->@*;
  return $frame && [$frame->@{qw(function lineno)}];
}

describe 'Sentry::Integration::MojoUserAgent' => sub {
  my $ua;
  my $span;

  before each => sub {
    fresh_scopes(
      Sentry::Client->new(options => {
        traces_sample_rate => 1,
        transport => Sentry::Transport::Memory->new,
      }),
    );

    Sentry::Integration::MojoUserAgent->new->setup_once;

    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->routes->get('/created' => sub ($c) {
      $c->render(text => 'ok', status => HTTP_CREATED);
    });
    $app->routes->get('/failing' => sub ($c) {
      $c->res->headers->header('Set-Cookie' => 'sid=1');
      $c->render(text => 'no', status => 500);
    });
    $ua = Mojo::UserAgent->new;
    $ua->server->app($app);

    $span = start_root_span();
  };

  after each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'records blocking requests' => sub {
    $ua->get('/created');

    my ($child) = children($span)->@*;
    is_matching
      [
        Sentry::Scope->get_isolation_scope->breadcrumbs,
        $child->{status},
        $child->{end_timestamp},
      ],
      [[http_crumb()], 'ok', timestamp()];
  };

  it 'finishes the span of a blocking request that dies as failed' => sub {
    Sentry::Scope->get_current_scope->set_span($span);
    $ua->on(start => sub (@) { die "refused\n" });

    my $error = eval {
      $ua->get('/created');
      1;
    }
      ? undef
      : $@;

    my ($child) = children($span)->@*;
    is_deeply [$error, $child->{status}, defined $child->{end_timestamp}],
      ["refused\n", 'error', !!1];
  };

  # Relative: the request goes to the application's own server
  it 'records the query apart from the URL' => sub {
    $ua->get('/created?token=abc&page=2');

    my $data = {
      url => '/created',
      'http.query' => '?token=[Filtered]&page=[Filtered]',
      'http.request.method' => 'GET',
      'http.response.status_code' => HTTP_CREATED,
      'http.response.body.size' => 2,
    };
    my ($child) = children($span)->@*;
    is_matching
      [
        Sentry::Scope->get_isolation_scope->breadcrumbs,
        $child->{name},
        attributes_of($child),
      ],
      [[http_crumb(%$data)], 'GET /created', http_attributes($data)];
  };

  it 'records a request that got no response as failed, not captured' => sub {
    my $url = 'http://127.0.0.1:' . Mojo::IOLoop::Server->generate_port . '/';

    my $tx = $ua->get($url);

    my $data = { url => $url, 'http.request.method' => 'GET' };
    my ($child) = children($span)->@*;
    is_matching
      [
        defined $tx->error,
        $child->{status},
        attributes_of($child),
        Sentry::Scope->get_isolation_scope->breadcrumbs,
        Sentry::Internal::Client::Cores->current->transport->events,
      ],
      [
        !!1,
        'error',
        http_attributes($data),
        [
          {
            type => 'http',
            category => 'http',
            timestamp => timestamp(),
            data => $data,
          },
        ],
        [],
      ];
  };

  it 'captures a failed request with capture_failed_requests' => sub {
    my %hint;
    my $client = with_options(
      Sentry::Scope->get_client,
      send_default_pii => 1,
      before_send => sub ($event, $hint) {
        %hint = $hint->%*;
        $event;
      },
    );

    my $tx = $ua->get($ua->server->url->path('/failing')->query(page => 2) => {
      Authorization => 'Bearer x',
    });

    my ($event) =
      Sentry::Internal::Client::Cores->of($client)->transport->events->@*;
    is_matching
      [
        $event->{request},
        $event->{contexts}{response},
        $hint{request},
        $hint{response},
      ],
      [
        {
          method => 'GET',
          url => $ua->server->url->path('/failing')->to_string,
          query_string => 'page=2',
          # What Mojolicious sent (Content-Length differs by version), less
          # the trace headers
          headers => { (sent_headers($tx)), Authorization => '[Filtered]' },
        },
        {
          type => 'response',
          status_code => 500,
          body_size => 2,
          headers => {
            $tx->res->headers->to_hash->%*,
            'Set-Cookie' => '[Filtered]',
          },
        },
        $tx->req,
        $tx->res,
      ];
  };

  # Where the request was sent: a non-blocking one's response arrives in the
  # event loop, whose stack says nothing of the request
  it 'captures a failed request with the stack that sent it' => sub {
    my $stop = sub (@) { Mojo::IOLoop->stop };
    my $non_blocking_url = $ua->server->nb_url->path('/failing');
    Fixture::MojoUserAgent::get($ua, $ua->server->url->path('/failing'));
    Fixture::MojoUserAgent::get_non_blocking($ua, $non_blocking_url, $stop);
    Mojo::IOLoop->start;

    is_deeply
      [
        map {
          sent_at($_)
        } Sentry::Internal::Client::Cores->current->transport->events->@*,
      ],
      [
        ['Fixture::MojoUserAgent::get', 9],
        ['Fixture::MojoUserAgent::get_non_blocking', 14],
      ];
  };

  # https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/:
  # integrations exclude requests matching the DSN, whoever sends them
  it 'leaves requests to the endpoints of the DSN alone' => sub {
    $ua->server
      ->app
      ->routes
      ->post('/api/1/envelope/' => sub ($c) {
        $c->render(text => '', status => 500);
      });
    my $url = $ua->server->url->path('/api/1/envelope/');
    my $client = with_options(
      Sentry::Scope->get_client,
      dsn => 'http://public@' . $url->host_port . '/1',
    );

    my $tx = $ua->post($url => '{}');

    is_deeply
      [
        children($span),
        Sentry::Scope->get_isolation_scope->breadcrumbs,
        scalar $tx->req->headers->header('sentry-trace'),
        Sentry::Internal::Client::Cores->of($client)->transport->events,
      ],
      [[], [], undef, []];
  };

  # Test::Mojo's requests: the application reports its errors itself
  it "captures no failed request to the application's own server" => sub {
    $ua->get('/failing');

    is_deeply(Sentry::Internal::Client::Cores->current->transport->events, []);
  };

  describe 'non-blocking requests' => sub {
    my $request_scope;
    my $span_sent_before_response;

    before each => sub {
      Sentry::Scope->with_isolation_scope(sub ($scope) {
        $request_scope = $scope;
        $ua->get('/created' => sub ($ua, $tx) { Mojo::IOLoop->stop });
        $span_sent_before_response = !!children($span)->@*;
      });

      Mojo::IOLoop->start;
    };

    it 'finishes the span when the response arrives' => sub {
      my ($child) = children($span)->@*;
      is_deeply
        [
          $span_sent_before_response,
          $child->{status},
          defined $child->{end_timestamp},
        ],
        [!!0, 'ok', 1];
    };

    it 'adds the breadcrumb to the isolation scope of the caller' => sub {
      is_matching
        [
          $request_scope->breadcrumbs,
          Sentry::Scope->get_isolation_scope->breadcrumbs,
        ],
        [[http_crumb()], []];
    };
  };

  it 'ends the span of a non-blocking request whose callback failed' => sub {
    my $called;
    stderr_of {
      Sentry::Internal::Phases->with_hook(
        sub ($name, $phase) {
          return $phase eq 'arguments' ? sub (@) { die "broken\n" } : undef;
        },
        sub {
          $ua->get('/created' => sub (@) {
            $called = 1;
            Mojo::IOLoop->stop;
          });
        },
      );
    };
    Mojo::IOLoop->start;

    is_deeply [$called, [map { $_->{name} } children($span)->@*]],
      [1, ['GET /created']];
  };

  it 'adds the trace headers, keeping baggage of others' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => { dsn => 'https://public@example.com/1' }),
    );
    my $context = Sentry::Scope->get_isolation_scope->propagation_context;

    my $headers = $ua->get('/created' => {
      baggage => 'other=1,sentry-release=old',
      'Sentry-Trace' => 'old',
    })->req->headers;

    is_deeply [$headers->header('sentry-trace'), $headers->header('baggage')],
      [
        join('-', $context->trace_id, $context->span_id),
        'other=1,sentry-environment=production,sentry-public_key=public' .
          sprintf(',sentry-sample_rand=%.6f', $context->sample_rand) .
          ',sentry-trace_id=' .
          $context->trace_id,
      ];
  };
};

runtests;
