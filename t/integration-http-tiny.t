use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Spec ();
use Fixture::HttpTiny ();
use HTTP::Tiny;
use Local::HttpServer;
use Local::Options qw(with_options);
use Local::Recorded qw(
  attributes_of breadcrumbs http_attributes sent_spans start_root_span
);
use Local::Scopes qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Internal::JSON qw(json_true);
use Sentry::Integration::HttpTiny;
use Sentry::Scope;
use Sentry::Internal::Tracing::Baggage qw(sentry_entries);
use Sentry::Test::Clock;
use Sentry::Internal::Transport::Connection;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Request;
use Sentry::Internal::Transport::Delivery::HttpTiny;

# The proxy of the developer's machine must not get in the way
delete @ENV{qw(
  http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
), qw(no_proxy NO_PROXY)};

use constant OK => "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

# The spans of the root as [op, name, attributes, status, origin]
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
    }
      grep { ($_->{parent_span_id} // '') eq $root->span_id }
      sent_spans()->@*,
  ];
}

sub header($request, $name) {
  return $request =~ /^\Q$name\E: ([^\r]*)\r$/mi ? $1 : undef;
}

describe 'Sentry::Integration::HttpTiny' => sub {
  my $clock;
  my $integration;
  my $span;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    $integration = Sentry::Integration::HttpTiny->new;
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
      "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n",
    );
    my $url = $server->url('/a');
    $url =~ s{://}{://user:secret@};

    my $response = HTTP::Tiny->new->get("$url?token=abc&page=2#frag");
    $server->requests;

    my $data = {
      url => $server->url('/a'),
      'http.query' => '?token=[Filtered]&page=[Filtered]',
      'http.request.method' => 'GET',
      'http.response.status_code' => 404,
      'http.response.body.size' => 0,
    };
    is_deeply [$response->{status}, spans($span), breadcrumbs()],
      [
        404,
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
            'auto.http.http_tiny',
          ],
        ],
        [
          {
            timestamp => EPOCH,
            type => 'http',
            category => 'http',
            level => 'warning',
            data => $data,
          },
        ],
      ];
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource
  it 'names the code that sent a slow request' => sub {
    $clock->unfreeze; # the request takes real time, above a threshold of 0
    with_options(
      Sentry::Scope->get_client,
      http_request_source_threshold_ms => 0,
    );
    my $server = Local::HttpServer->start(OK);
    Fixture::HttpTiny::get($server->url('/a'));
    $server->requests;
    $span->end;

    my ($request) =
      grep { ($_->{parent_span_id} // '') eq $span->span_id } sent_spans()->@*;
    my %attributes = $request->{attributes}->%*;
    is_deeply
      { map { ($_ => $attributes{$_}) } grep { /^code\./ } keys %attributes },
      {
        'code.file.path' => File::Spec->abs2rel($INC{'Fixture/HttpTiny.pm'}),
        'code.line.number' => 11,
        'code.function.name' => 'Fixture::HttpTiny::__ANON__',
      };
  };

  it 'records a request that got no response as internal error' => sub {
    my $server = Local::HttpServer->start(OK);
    my $url = $server->url('/');
    $server->stop;

    my $response = HTTP::Tiny->new(timeout => 2)->post($url);

    my $data = { url => $url, 'http.request.method' => 'POST' };
    is_deeply [$response->{status}, spans($span), breadcrumbs()],
      [
        599,
        [
          [
            'http.client',
            "POST $url",
            http_attributes($data),
            'error',
            'auto.http.http_tiny',
          ],
        ],
        [
          {
            timestamp => EPOCH,
            type => 'http',
            category => 'http',
            data => $data,
          },
        ],
      ];
  };

  # The application need not look at the response
  it 'records the response to a request called in void context' => sub {
    my $server = Local::HttpServer->start(OK);

    HTTP::Tiny->new->get($server->url('/a'));
    $server->requests;

    is_deeply [[map { $_->[3] } spans($span)->@*], breadcrumbs()],
      [
        ['ok'],
        [
          {
            timestamp => EPOCH,
            type => 'http',
            category => 'http',
            level => 'info',
            data => {
              url => $server->url('/a'),
              'http.request.method' => 'GET',
              'http.response.status_code' => 200,
              'http.response.body.size' => 2,
            },
          },
        ],
      ];
  };

  it 'records a redirect chain as one request' => sub {
    my $target = Local::HttpServer->start(OK);
    my $server = Local::HttpServer->start(
      "HTTP/1.1 302 Found\r\nLocation: " .
        $target->url('/b') .
        "\r\nContent-Length: 0\r\n\r\n",
    );

    my $response = HTTP::Tiny->new->get($server->url('/a'));

    is_deeply
      [
        $response->{status},
        [map { $_->[1], $_->[3] } spans($span)->@*],
        scalar $server->requests->@*,
        scalar $target->requests->@*,
      ],
      [200, ['GET ' . $server->url('/a'), 'ok'], 1, 1];
  };

  describe 'trace propagation' => sub {
    it 'adds the headers to a copy of the options' => sub {
      my $server = Local::HttpServer->start(OK);
      my $options = { headers => { Baggage => 'other=1' } };
      my $http = HTTP::Tiny->new(default_headers => { baggage => 'ignored=1' });

      $http->get($server->url('/'), $options);

      my ($request) = $server->requests->@*;
      my ($child) = grep { !$_->{is_segment} } sent_spans()->@*;
      is_deeply
        [
          header($request, 'sentry-trace'),
          header($request, 'baggage') =~ /\A(other=1),sentry-/ ? $1 : undef,
          $options,
        ],
        [
          join('-', $span->trace_id, $child->{span_id}, 1),
          'other=1',
          { headers => { Baggage => 'other=1' } },
        ];
    };

    it 'keeps the baggage of the default headers' => sub {
      my $server = Local::HttpServer->start(OK);

      HTTP::Tiny->new(default_headers => { Baggage => 'other=1' })->get(
        $server->url('/'),
      );

      like header($server->requests->[0], 'baggage'), qr/\Aother=1,sentry-/;
    };

    # E.g. one forwarded from upstream, at the limits of the W3C
    it 'keeps the entries of Sentry within the limits of baggage' => sub {
      my $server = Local::HttpServer->start(OK, OK);
      my $full = join ',', map { "other$_=1" } 1 .. 180;
      my $http = HTTP::Tiny->new;
      $http->get($server->url('/'), { headers => { baggage => $full } });
      $http->get($server->url('/'));

      my ($from_full, $alone) =
        map { sentry_entries(header($_, 'baggage')) } $server->requests->@*;
      is_deeply [$from_full, $from_full->{trace_id}], [$alone, $span->trace_id];
    };

    it 'adds them only to requests to matching URLs of a redirect chain' => sub {
      my $target = Local::HttpServer->start(OK);
      my $server = Local::HttpServer->start(
        "HTTP/1.1 302 Found\r\nLocation: " .
          $target->url('/b') .
          "\r\nContent-Length: 0\r\n\r\n",
      );
      with_options(Sentry::Scope->get_client, trace_propagation_targets => [
        $server->url('/'),
      ]);

      HTTP::Tiny->new->get($server->url('/a'));

      is_deeply
        [
          map { defined header($_->requests->[0], 'sentry-trace') }
            $server,
            $target,
        ],
        [!!1, !!0];
    };
  };

  it 'captures a failed request with capture_failed_requests' => sub {
    my $client = with_options(Sentry::Scope->get_client, send_default_pii => 1);
    my %hint;
    $client = with_options($client, before_send => sub ($event, $hint) {
      %hint = $hint->%*;
      $event;
    });
    my $server = Local::HttpServer->start(
      "HTTP/1.1 503 Service Unavailable\r\n" .
        "Set-Cookie: sid=1\r\nContent-Length: 0\r\n\r\n",
    );

    my $response = HTTP::Tiny->new(default_headers => {
      Accept => 'text/plain',
    })->get($server->url('/a'), { headers => { Authorization => 'Bearer x' } });
    $server->requests;

    my ($event) =
      Sentry::Internal::Client::Cores->of($client)->transport->events->@*;
    is_deeply
      [
        $event->{request},
        $event->{contexts}{response},
        $event->{exception}{values}[0]{mechanism},
        $hint{response},
        [sort keys $hint{request}->%*],
      ],
      [
        {
          method => 'GET',
          url => $server->url('/a'),
          headers => { Accept => 'text/plain', Authorization => '[Filtered]' },
        },
        {
          type => 'response',
          status_code => 503,
          body_size => 0,
          headers => {
            'set-cookie' => '[Filtered]',
            'content-length' => '0',
            connection => 'close',
          },
        },
        { type => 'auto.http.http_tiny', handled => json_true },
        $response,
        [qw(headers method url)],
      ];
  };

  # Two places calling a failing backend, the second retrying: one issue
  # per status, not per place
  it 'groups failed requests by server, not by the calling code' => sub {
    my $client = Sentry::Scope->get_client;
    my $server = Local::HttpServer->start(
      map { "HTTP/1.1 $_\r\nContent-Length: 0\r\n\r\n" }
        '502 Bad Gateway',
        '502 Bad Gateway',
        '503 Service Unavailable',
    );

    my $fetch_item = sub ($id) {
      HTTP::Tiny->new->get($server->url("/items/$id"));
    };
    my $retrying = sub ($id) {
      HTTP::Tiny->new->get($server->url("/items/$id")) for 1, 2;
    };
    $fetch_item->(1);
    $retrying->(2);
    $server->requests;

    my $origin = $server->url('') =~ s{/\z}{}r;
    is_deeply
      [
        map { $_->{fingerprint} } Sentry::Internal::Client::Cores->of(
          $client,
        )->transport->events->@*,
      ],
      [
        (['HTTPClientError', $origin, '502']) x 2,
        ['HTTPClientError', $origin, '503'],
      ];
  };

  it 'records no span without parent and counts it' => sub {
    $span->end;
    fresh_scopes(Sentry::Scope->get_client);
    my $server = Local::HttpServer->start(OK);

    HTTP::Tiny->new->get($server->url('/'));
    my ($request) = $server->requests->@*;

    my $client = Sentry::Scope->get_client;
    $client->flush;
    is_deeply
      [
        scalar(grep { !$_->{is_segment} } sent_spans()->@*),
        defined header($request, 'sentry-trace'),
        Sentry::Internal::Client::Cores->of(
          $client,
        )->transport->discarded_events,
      ],
      [
        0,
        !!1,
        [{ reason => 'no_parent_span', category => 'span', quantity => 1 }],
      ];
  };

  # https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/:
  # integrations exclude requests matching the DSN, whoever sends them; a
  # failed one captured would go to the Sentry that failed
  it 'leaves requests to the endpoints of the DSN alone' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n",
    );
    my $client = with_options(
      Sentry::Scope->get_client,
      dsn => $server->url('/1') =~ s{://}{://public@}r,
    );

    HTTP::Tiny->new->post($server->url('/api/1/envelope/'), {
      content => '{}',
    });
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

  it 'leaves the requests of the SDK to Sentry alone' => sub {
    my $server = Local::HttpServer->start(OK);
    my $url = $server->url('/api/1/envelope/');
    my $sender = Sentry::Internal::Transport::Delivery::HttpTiny->new(
      connection => Sentry::Internal::Transport::Connection->new(url => $url),
      timeout => 2,
    );

    $sender->send(
      Sentry::Internal::Transport::Request->new(
        url => $url,
        headers => { 'X-Sentry-Auth' => 'Sentry sentry_key=key' },
        body => 'envelope',
        envelope => 'not used',
        on_response => sub (@) {},
      ),
    );

    is_deeply
      [
        spans($span),
        breadcrumbs(),
        header($server->requests->[0], 'sentry-trace'),
      ],
      [[], [], undef];
  };

  # Also those of another client of the process, sending to its own DSN
  it 'leaves requests with the auth header of Sentry alone' => sub {
    my $server = Local::HttpServer->start(OK);

    HTTP::Tiny->new->post($server->url('/api/2/envelope/'), {
      content => '{}',
      headers => { 'x-sentry-auth' => 'Sentry key' },
    });

    is_deeply
      [
        spans($span),
        breadcrumbs(),
        header($server->requests->[0], 'sentry-trace'),
      ],
      [[], [], undef];
  };

  it 'records nothing without the integration' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => {
        default_integrations => 0,
        transport => Sentry::Transport::Memory->new,
      }),
    );
    my $server = Local::HttpServer->start(OK);

    HTTP::Tiny->new->get($server->url('/'));

    is_deeply
      [
        spans($span),
        breadcrumbs(),
        header($server->requests->[0], 'sentry-trace'),
      ],
      [[], [], undef];
  };

  it 'croaks at the caller on wrong arguments, as without the SDK' => sub {
    my $error = eval {
      Fixture::HttpTiny::request_without_url();
      1;
    }
      ? undef
      : $@;

    like $error,
      qr/\AUsage: .* at \Q$INC{'Fixture\/HttpTiny.pm'}\E line 17\.\n\z/s;
  };
};

runtests;
