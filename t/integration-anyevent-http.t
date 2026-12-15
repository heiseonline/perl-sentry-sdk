use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# The pure-Perl loop unless a test running this one picks another backend
BEGIN {
  $ENV{PERL_ANYEVENT_MODEL} //= 'Perl';

  # Its checks wrap callbacks themselves
  delete $ENV{PERL_ANYEVENT_STRICT};
}

BEGIN {
  eval {
    require AnyEvent::HTTP;
    1;
  } or plan skip_all => 'AnyEvent::HTTP not installed';
}

# Imported before the integration is installed: the copies must be wrapped
use AnyEvent;
use AnyEvent::HTTP;
use File::Spec ();
use Fixture::AnyEventHTTP ();
use Local::Event qw(throw_frames);
use Local::Capture qw(stderr_of);
use Local::HttpServer;
use Local::Options qw(with_options);
use Local::Recorded qw(
  attributes_of breadcrumbs http_attributes sent_spans start_root_span
);
use Local::Scopes qw(fresh_scopes);
use Scalar::Util qw(weaken);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Integration::AnyEventHTTP;
use Sentry::Internal::Phases ();
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

# The proxy of the developer's machine must not get in the way
delete @ENV{qw(
  http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
), qw(no_proxy NO_PROXY)};
AnyEvent::HTTP::set_proxy(undef);

use constant OK =>
  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n" . "Connection: close\r\n\r\nok";

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# The children of the root as [op, name, attributes, status, origin]
sub spans($root) {
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        attributes_of($_),
        $_->{status},
        $_->{attributes}{'sentry.origin'},
      ]
    } children($root)->@*,
  ];
}

sub children($root) {
  return [
    grep { ($_->{parent_span_id} // '') eq $root->span_id } sent_spans()->@*,
  ];
}

sub breadcrumb($data, $level = undef) {
  return {
    timestamp => EPOCH,
    type => 'http',
    category => 'http',
    defined $level ? (level => $level) : (),
    data => $data,
  };
}

sub header($request, $name) {
  return $request =~ /^\Q$name\E: ([^\r]*)\r$/mi ? $1 : undef;
}

# Runs the loop until $cv is sent, at most 5 seconds
sub wait_for($cv) {
  my $timeout = AE::timer 5, 0, sub { $cv->croak('timeout') };
  return $cv->recv;
}

# Sends a request and returns the status, once the callback ran
sub fetch($method, $url, @options) {
  my $done = AE::cv;
  http_request $method => $url, @options, sub ($body, $headers) {
    $done->send($headers->{Status});
  };
  return wait_for($done);
}

sub redirect_to($url) {
  return (
    "HTTP/1.1 302 Found\r\nLocation: $url\r\n" .
    "Content-Length: 0\r\nConnection: close\r\n\r\n"
  );
}

# The tag "unit" of the isolation scope in effect, e.g. in a callback
sub unit() {
  Sentry::Scope->get_isolation_scope->tags->{unit} // 'process';
}

sub in_unit($name, $code) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => $name);
    return $code->();
  });
}

# The function and line of the fixture the event's stack is innermost at
sub sent_at($event) {
  my ($frame) = grep {
    ($_->{module} // '') =~ /\AFixture::/
  } reverse throw_frames($event)->@*;
  return $frame && [$frame->@{qw(function lineno)}];
}

describe 'Sentry::Integration::AnyEventHTTP' => sub {
  my $clock;
  my $integration;
  my $span;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    $integration = Sentry::Integration::AnyEventHTTP->new;
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        dsn => 'https://public@o42.ingest.example.com/1',
        release => '1.0',
        traces_sample_rate => 1,
        integrations => [$integration],
        transport => Sentry::Transport::Memory->new,
      }),
    );
    $integration->setup_once;

    $span = start_root_span();
  };

  after each => sub { $clock->unfreeze };

  it 'records a request as span and breadcrumb' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 404 Not Found\r\n" .
        "Content-Length: 9\r\nConnection: close\r\n\r\nnot found",
    );
    my $url = $server->url('/a');
    $url =~ s{://}{://user:secret@};

    # Held until the response arrived, the guard cancels nothing
    my $done = AE::cv;
    my $guard = http_get "$url?token=abc&page=2#frag", sub ($body, $headers) {
      $done->send([$body, $headers->{Status}]);
    };
    my $response = wait_for($done);
    undef $guard;
    $server->requests;

    my $data = {
      url => $server->url('/a'),
      'http.query' => '?token=[Filtered]&page=[Filtered]',
      'http.request.method' => 'GET',
      'http.response.status_code' => 404,
      'http.response.body.size' => 9,
    };
    is_deeply [$response, spans($span), breadcrumbs()],
      [
        ['not found', 404],
        [
          [
            'http.client',
            'GET ' . $server->url('/a'),
            http_attributes(
              $data,
              'url.full' => $server->url(
                '/a?token=[Filtered]&page=[Filtered]#frag',
              ),
            ),
            'error',
            'auto.http.anyevent_http',
          ],
        ],
        [breadcrumb($data, 'warning')],
      ];
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource:
  # the code that sent it, though the response arrives in the event loop
  it 'names the code that sent a slow request' => sub {
    my $server = Local::HttpServer->start(OK);
    my $done = AE::cv;
    Fixture::AnyEventHTTP::get($server->url('/a'), $done);
    $clock->advance(1);
    wait_for($done);
    $server->requests;

    my %attributes = children($span)->[0]{attributes}->%*;
    is_deeply
      { map { ($_ => $attributes{$_}) } grep { /^code\./ } keys %attributes },
      {
        'code.file.path' => File::Spec->abs2rel(
          $INC{'Fixture/AnyEventHTTP.pm'},
        ),
        'code.line.number' => 11,
        'code.function.name' => 'Fixture::AnyEventHTTP::get',
      };
  };

  # https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/:
  # integrations exclude requests matching the DSN, whoever sends them
  it 'leaves requests to the endpoints of the DSN alone' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 500 Oops\r\n" .
        "Content-Length: 0\r\nConnection: close\r\n\r\n",
    );
    my $client = with_options(
      Sentry::Scope->get_client,
      dsn => $server->url('/1') =~ s{://}{://public@}r,
    );

    fetch(POST => $server->url('/api/1/envelope/'), body => '{}');
    my ($request) = $server->requests->@*;

    is_deeply
      [
        spans($span),
        breadcrumbs(),
        header($request, 'sentry-trace'),
        Sentry::Internal::Client::Cores->of($client)->transport->events,
      ],
      [[], [], undef, []];
  };

  # Also those of another client of the process, sending to its own DSN
  it 'leaves requests with the auth header of Sentry alone' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    );

    fetch(POST => $server->url('/api/2/envelope/'), body => '{}', headers => {
      'X-Sentry-Auth' => 'Sentry sentry_key=other',
    });
    my ($request) = $server->requests->@*;

    is_deeply [spans($span), breadcrumbs(), header($request, 'sentry-trace')],
      [[], [], undef];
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
    my $server = Local::HttpServer->start(
      "HTTP/1.1 500 Oops\r\n" .
        "Set-Cookie: sid=1\r\nContent-Length: 2\r\n" .
        "Connection: close\r\n\r\nno",
    );
    my $url = $server->url('/a?page=2');

    my $status = fetch(GET => $url, headers => { Authorization => 'Bearer x' });
    $server->requests;

    my ($event) =
      Sentry::Internal::Client::Cores->of($client)->transport->events->@*;
    my ($body, $headers) = $hint{response}->@*;
    is_deeply
      [
        $status,
        $event->{request},
        $event->{contexts}{response},
        $hint{request},
        $body,
        $headers->{Status},
      ],
      [
        500,
        {
          method => 'GET',
          url => $server->url('/a'),
          query_string => 'page=2',
          headers => { Authorization => '[Filtered]' },
        },
        {
          type => 'response',
          status_code => 500,
          body_size => 2,
          headers => {
            'set-cookie' => '[Filtered]',
            'content-length' => 2,
            connection => 'close',
          },
        },
        {
          method => 'GET',
          url => $url,
          headers => { Authorization => 'Bearer x' },
        },
        'no',
        500,
      ];
  };

  # E.g. a test switching clients while a request is under way
  it 'records the response by the client that sent the request' => sub {
    my $own = with_options(Sentry::Scope->get_client, max_breadcrumbs => 0);
    my $other = Sentry::Client->new(options => {
      dsn => 'https://public@o42.ingest.example.com/2',
      transport => Sentry::Transport::Memory->new,
    });
    my $server = Local::HttpServer->start(
      "HTTP/1.1 500 Oops\r\n" .
        "Content-Length: 2\r\nConnection: close\r\n\r\nno",
    );
    my $done = AE::cv;
    http_request GET => $server->url('/a'), sub { $done->send };
    Sentry::Scope->get_global_scope->set_client($other);

    wait_for($done);
    $server->requests;

    is_deeply
      [
        map {
          scalar Sentry::Internal::Client::Cores->of($_)->transport->events->@*
        } $own, $other,
      ],
      [1, 0],
      'captured by the client of the request';
    is_deeply breadcrumbs(), [], 'with its max_breadcrumbs';
  };

  # The response arrives in the event loop, whose stack says nothing of the
  # request: its event has the stack of the code that sent it
  it 'captures a failed request with the stack that sent it' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 500 Oops\r\n" .
        "Content-Length: 0\r\nConnection: close\r\n\r\n",
    );
    my $done = AE::cv;
    Fixture::AnyEventHTTP::get($server->url('/a'), $done);
    wait_for($done);
    $server->requests;

    my ($event) =
      Sentry::Internal::Client::Cores->current->transport->events->@*;
    is_deeply sent_at($event), ['Fixture::AnyEventHTTP::get', 11];
  };

  it 'records a request that got no response as internal error' => sub {
    my $server = Local::HttpServer->start(OK);
    my $url = $server->url('/');
    $server->stop;

    my $status = fetch(POST => $url, body => 'x');

    my $data = { url => $url, 'http.request.method' => 'POST' };
    is_deeply [$status, spans($span), breadcrumbs()],
      [
        595,
        [
          [
            'http.client',
            "POST $url",
            http_attributes($data),
            'error',
            'auto.http.anyevent_http',
          ],
        ],
        [breadcrumb($data)],
      ];
  };

  it 'records a URL AnyEvent::HTTP rejects, called back right away' => sub {
    my @status;
    my @result = http_get 'ftp://127.0.0.1/file', sub ($body, $headers) {
      push @status, $headers->{Status};
      'returned';
    };

    my $data = {
      url => 'ftp://127.0.0.1/file',
      'http.request.method' => 'GET',
    };
    is_deeply [\@status, \@result, spans($span), breadcrumbs()],
      [
        [599],
        ['returned'],
        [
          [
            'http.client',
            'GET ftp://127.0.0.1/file',
            {
              'url.full' => 'ftp://127.0.0.1/file',
              'server.address' => '127.0.0.1',
              'http.request.method' => 'GET',
            },
            'error',
            'auto.http.anyevent_http',
          ],
        ],
        [breadcrumb($data)],
      ];
  };

  it 'records a redirect chain as one request' => sub {
    my $target = Local::HttpServer->start(OK);
    my $server = Local::HttpServer->start(redirect_to($target->url('/b')));

    my $status = fetch(GET => $server->url('/a'));

    is_deeply
      [
        $status,
        [map { $_->[1], $_->[3] } spans($span)->@*],
        scalar $server->requests->@*,
        scalar $target->requests->@*,
      ],
      [200, ['GET ' . $server->url('/a'), 'ok'], 1, 1];
  };

  describe 'cancelled requests' => sub {
    my $data;
    my $expected = sub ($url) {
      $data = { url => $url, 'http.request.method' => 'GET' };
      return [
        [
          [
            'http.client',
            "GET $url",
            http_attributes($data),
            'ok',
            'auto.http.anyevent_http',
          ],
        ],
        [breadcrumb($data)],
      ];
    };

    it 'records a request whose guard was dropped as not failed' => sub {
      my $server = Local::HttpServer->start(undef);
      my $url = $server->url('/');
      my $called = 0;
      my $guard = http_get $url, sub (@) { $called++ };

      # While the server waits with the response
      my $sent = AE::cv;
      my $timer = AE::timer 0, 0.01, sub {
        $sent->send if $server->wait_for_request(0);
      };
      wait_for($sent);
      undef $guard;
      $server->stop;

      is_deeply [spans($span), breadcrumbs(), $called],
        [$expected->($url)->@*, 0];
    };

    it 'records a request cancelled by on_header as not failed' => sub {
      my $server = Local::HttpServer->start(OK);
      my $url = $server->url('/');

      my $status = fetch(GET => $url, on_header => sub (@) { 0 });
      $server->requests;

      is_deeply [$status, spans($span), breadcrumbs()],
        [598, $expected->($url)->@*];
    };
  };

  # Once cancelled, AnyEvent::HTTP itself keeps the callback
  it 'frees an answered request with its callback and scopes' => sub {
    my $server = Local::HttpServer->start(OK);
    my $done = AE::cv;
    my @weak;
    in_unit(request => sub {
      my $cb = sub (@) { $done->send };
      weaken($weak[0] = $cb);
      weaken($weak[1] = Sentry::Scope->get_isolation_scope);
      http_get $server->url('/'), $cb;
    });
    wait_for($done);
    $server->requests;

    is_deeply \@weak, [undef, undef];
  };

  describe 'trace propagation' => sub {
    it 'adds the headers to a copy of the headers' => sub {
      my $server = Local::HttpServer->start(OK);
      my $headers = { Baggage => 'other=1', 'X-Custom' => 'kept' };

      fetch(GET => $server->url('/'), headers => $headers);

      my ($request) = $server->requests->@*;
      my ($child) = children($span)->@*;
      is_deeply
        [
          header($request, 'sentry-trace'),
          header($request, 'baggage') =~ /\A(other=1),sentry-/ ? $1 : undef,
          header($request, 'x-custom'),
          $headers,
        ],
        [
          join('-', $span->trace_id, $child->{span_id}, 1),
          'other=1',
          'kept',
          { Baggage => 'other=1', 'X-Custom' => 'kept' },
        ];
    };

    it 'adds them only to requests to matching URLs of a redirect chain' => sub {
      my $target = Local::HttpServer->start(OK);
      my $server = Local::HttpServer->start(redirect_to($target->url('/b')));
      with_options(Sentry::Scope->get_client, trace_propagation_targets => [
        $server->url('/'),
      ]);

      fetch(GET => $server->url('/a'));

      is_deeply
        [
          map { defined header($_->requests->[0], 'sentry-trace') }
            $server,
            $target,
        ],
        [!!1, !!0];
    };

    # No span is made for the request there: the active span carries the
    # trace, also for the requests of the chain sent from the loop
    it 'passes on a negative decision in a trace sampled out, along a redirect chain' => sub {
      $span->end;
      with_options(Sentry::Scope->get_client, traces_sample_rate => 0);
      my $root = start_root_span();
      my @expected = (Sentry::SDK->get_traceparent, Sentry::SDK->get_baggage);
      my $target = Local::HttpServer->start(OK);
      my $server = Local::HttpServer->start(redirect_to($target->url('/b')));

      fetch(GET => $server->url('/a'));
      $root->end;

      is_deeply
        [
          [$expected[0] =~ /-0\z/ ? 'negative' : 'not negative'],
          map {
            my ($request) = $_->requests->@*;
            [header($request, 'sentry-trace'), header($request, 'baggage')];
          } $server, $target,
        ],
        [['negative'], ([@expected]) x 2];
    };
  };

  describe 'scopes' => sub {
    it 'keeps the parent span for requests in the callback' => sub {
      my $server = Local::HttpServer->start(OK, OK);
      my $done = AE::cv;
      http_get $server->url('/first'), sub (@) {
        http_get $server->url('/second'), sub (@) { $done->send };
      };
      wait_for($done);
      $server->requests;

      is_deeply
        [map { [$_->{name}, $_->{parent_span_id}] } children($span)->@*],
        [
          ['GET ' . $server->url('/first'), $span->span_id],
          ['GET ' . $server->url('/second'), $span->span_id],
        ];
    };

    it 'keeps concurrent requests apart' => sub {
      my $server = Local::HttpServer->start(OK, OK);
      my $done = AE::cv;
      my %seen;
      for my $name (qw(first second)) {
        $done->begin;
        in_unit($name => sub {
          http_get $server->url("/$name"), sub (@) {
            $seen{$name} = [unit, breadcrumbs()];
            $done->end;
          };
        });
      }
      wait_for($done);
      $server->requests;

      is_deeply [\%seen, breadcrumbs()],
        [
          {
            map {
              my $data = {
                url => $server->url("/$_"),
                'http.request.method' => 'GET',
                'http.response.status_code' => 200,
                'http.response.body.size' => 2,
              };
              ($_ => [$_, [breadcrumb($data, 'info')]]);
            } qw(first second),
          },
          [],
        ];
    };
  };

  it 'ends the span of a request whose recording callback failed' => sub {
    my $server = Local::HttpServer->start(OK);
    my $status;
    stderr_of {
      Sentry::Internal::Phases->with_hook(
        sub ($name, $phase) {
          return $phase eq 'arguments' ? sub (@) { die "broken\n" } : undef;
        },
        sub { $status = fetch(GET => $server->url('/a')) },
      );
    };
    $server->requests;

    is_deeply [$status, [map { $_->[1] } spans($span)->@*]],
      [200, ['GET ' . $server->url('/a')]];
  };

  it 'records nothing without the integration' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        default_integrations => 0,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    my $server = Local::HttpServer->start(OK);

    fetch(GET => $server->url('/'));

    is_deeply
      [
        spans($span),
        breadcrumbs(),
        header($server->requests->[0], 'sentry-trace'),
      ],
      [[], [], undef];
  };
};

runtests;
