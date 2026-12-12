use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Spec                         ();
use Fixture::InstrumentationHttpClient ();
use Local::Recorded      qw(breadcrumbs sent_spans start_root_span);
use Local::Match         qw(is_matching anything);
use Sentry::Client::NoOp ();
use Sentry::Instrumentation::HttpClient          ();
use Sentry::Instrumentation::HttpClient::Request ();
use Sentry::Internal::TransactionSource          ();
use Sentry::Internal::URL                        ();
use Sentry::Instrumentation::Web::Request        ();
use Sentry::Internal::JSON                       qw(true);
use Sentry::Options                              ();
use Sentry::Scope                                ();
use Sentry::SDK                                  ();
use Sentry::Test                                 ();
use Sentry::Test::Clock                          ();

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

# A token in the path, credentials, a sensitive parameter in the query and
# in the fragment
use constant URL => 'https://jane:hunter2@api.example.com:8443/v1/reset/'
  . '3f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c/items?token=abc&page=2'
  . '#access_token=xyz&state=1';

# Fresh scopes: breadcrumbs of one example do not reach the next
sub start ($options = {}) {
  return Sentry::Test->start($options)->reset;
}

sub http (%attributes) {
  return Sentry::Instrumentation::HttpClient->new(
    origin => 'auto.http.test',
    %attributes
  );
}

describe 'Sentry::Instrumentation::HttpClient' => sub {
  my $clock;

  before each => sub { $clock = Sentry::Test::Clock->freeze(EPOCH) };

  after each => sub {
    Sentry::Test->stop;
    $clock->unfreeze;
  };

  describe 'is_to_sentry()' => sub {
    my $dsn = 'https://key@sentry.example.com/42';

    it 'is true for the endpoints of the DSN' => sub {
      start({ dsn => $dsn });

      is_deeply [
        map { http->is_to_sentry($_) } undef,
        'https://sentry.example.com/api/42/envelope/',
        'https://api.example.com/v1/items'
        ],
        [!!0, !!1, !!0];
    };

    # The SDK's own requests carry it, also to the DSN of another client
    it 'is true for requests with the auth header of Sentry' => sub {
      start({ dsn => $dsn });
      my $url     = 'https://other.example.com/api/1/envelope/';
      my %headers = ('X-Sentry-Auth' => 'Sentry sentry_key=other');

      is_deeply [
        http->is_to_sentry($url, { 'x-sentry-auth' => 'Sentry' }),
        http->is_to_sentry($url, sub ($name) { $headers{$name} }),
        http->is_to_sentry($url, { 'Content-Type' => 'text/plain' }),
        http->is_to_sentry($url, sub ($name) {undef}),
        ],
        [!!1, !!1, !!0, !!0];
    };
  };

  describe 'request()' => sub {
    # Values of the query only with send_default_pii, as in the events of
    # failed requests: search terms, mail addresses and ids name people
    it 'records the URL in the attributes of the span as the spec shows it' =>
      sub {
        start({ traces_sample_rate => 1 });

        my $request = http()->request(GET => URL);

        is_deeply [$request->span_context, $request->breadcrumb_data],
        [
          {
            op          => 'http.client',
            description => 'GET https://api.example.com:8443/v1/reset/*/items',
            data        => {
                'url.full' => 'https://api.example.com:8443/v1/reset/*/items'
              . '?token=[Filtered]&page=[Filtered]'
              . '#access_token=[Filtered]&state=[Filtered]',
              'http.query'          => '?token=[Filtered]&page=[Filtered]',
              'http.request.method' => 'GET',
              'server.address'      => 'api.example.com',
              'server.port'         => 8443,
            },
          },
          {
            url          => 'https://api.example.com:8443/v1/reset/*/items',
            'http.query' => '?token=[Filtered]&page=[Filtered]',
            'http.request.method' => 'GET',
          }
        ];
      };

    it 'keeps ids, tokens and query values with send_default_pii' => sub {
      start({ send_default_pii => 1 });

      my $request = http()->request(GET => URL);

      my $path = '/v1/reset/3f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c/items';
      is_deeply $request->span_context,
        {
          op          => 'http.client',
          description => "GET https://api.example.com:8443$path",
          data        => {
              'url.full' => "https://api.example.com:8443$path"
            . '?token=[Filtered]&page=2#access_token=[Filtered]&state=1',
            'http.query'          => '?token=[Filtered]&page=2',
            'http.request.method' => 'GET',
            'server.address'      => 'api.example.com',
            'server.port'         => 8443,
          },
        };
    };

    it_each 'takes the port of %s from its scheme' => [
      ['http://example.com/',  80],
      ['https://example.com/', 443],
      ['HTTPS://example.com/', 443],
      ['http://[::1]:8080/',   8080, '::1'],
      ['ftp://example.com/',   undef],
      ['/relative?page=2',     undef, undef],
    ] => sub ($url, $port, $address = 'example.com') {
      start();

      my $data = http()->request(GET => $url)->span_context->{data};

      is_deeply [$data->@{qw(server.address server.port)}], [$address, $port];
    };

    it 'filters pairs of a hash route after its "?"' => sub {
      start({ send_default_pii => 1 });

      my $data
        = http()
        ->request(GET => 'https://example.com/#/callback' . '?token=abc&tab=2')
        ->span_context->{data};

      is_deeply $data,
        {
          'url.full' => 'https://example.com/#/callback?token=[Filtered]&tab=2',
          'http.request.method' => 'GET',
          'server.address'      => 'example.com',
          'server.port'         => 443,
        };
    };
  };

  describe 'record_response()' => sub {
    it_each 'records a response with status %s at level %s' =>
      [[200, 'info'], [302, 'info'], [404, 'warning'], [503, 'error'],] =>
      sub ($status, $level) {
        start();
        my $http    = http();
        my $request = $http->request(GET => 'https://example.com/a');

        $http->record_response(
          undef, $request,
          status    => $status,
          body_size => '12',
        );

        is_deeply breadcrumbs(),
        [{
          timestamp => EPOCH,
          type      => 'http',
          category  => 'http',
          level     => $level,
          data      => {
            url                         => 'https://example.com/a',
            'http.request.method'       => 'GET',
            'http.response.status_code' => $status,
            'http.response.body.size'   => 12,
          },
        }];
      };

    # The HTTP client refuses it itself, e.g. LWP with 400
    it 'records no request without method or URL' => sub {
      start();
      my $http = http();

      is_deeply [
        $http->request(undef, 'https://example.com/a'),
        $http->request(GET => undef)
        ],
        [undef, undef];
    };

    it 'records a request without response without level' => sub {
      start();
      my $http    = http();
      my $request = $http->request(POST => 'https://example.com/a');

      $http->record_response(undef, $request);

      is_deeply breadcrumbs(),
        [{
          timestamp => EPOCH,
          type      => 'http',
          category  => 'http',
          data      =>
          { url => 'https://example.com/a', 'http.request.method' => 'POST', },
        }];
    };
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource:
  # the code that sent a request whose response took longer than the
  # threshold, taken where the request starts (the response of an
  # asynchronous client arrives in the event loop, without that code)
  describe 'request source' => sub {
    # The code.* attributes of the span of a request whose response took
    # $seconds
    my $source = sub ($seconds, %options) {
      my $how = delete $options{how} // {};
      start({ traces_sample_rate => 1, %options });
      start_root_span();
      my $span
        = Sentry::SDK->start_span({ name => 'GET https://example.com/a' });
      my $http    = http();
      my $request = Fixture::InstrumentationHttpClient::request(
        $http,
        GET => 'https://example.com/a',
        $how->%*
      );
      $clock->advance($seconds);
      $http->record_response($span, $request, status => 200);
      $span->end;

      my ($sent) = grep { $_->{span_id} eq $span->span_id } sent_spans()->@*;
      my %attributes = $sent->{attributes}->%*;
      return { map { ($_ => $attributes{$_}) }
        grep {/^code\./} keys %attributes };
    };

    it 'names the code that sent a slow request' => sub {
      is_deeply $source->(0.2),
        {
          'code.file.path' =>
          File::Spec->abs2rel($INC{'Fixture/InstrumentationHttpClient.pm'}),
          'code.line.number'   => 8,
          'code.function.name' => 'Fixture::InstrumentationHttpClient::request',
        };
    };

    it 'leaves requests within the threshold of 100 ms alone' => sub {
      my ($attributes) = $source->(0.1);

      is_deeply $attributes, {};
    };

    it 'takes http_request_source_threshold_ms' => sub {
      my ($attributes)
        = $source->(0.2, http_request_source_threshold_ms => 500);

      is_deeply $attributes, {};
    };

    it 'can be disabled' => sub {
      my ($attributes) = $source->(0.2, enable_http_request_source => 0);

      is_deeply $attributes, {};
    };

    # Their frames are taken for the events of failures all the same
    it 'can be disabled for asynchronous requests' => sub {
      my ($attributes) = $source->(
        0.2,
        enable_http_request_source => 0,
        how                        => { asynchronous => 1 }
      );

      is_deeply $attributes, {};
    };
  };

  describe 'propagate_trace()' => sub {

    sub propagated () {
      my %headers;
      my $root = start_root_span();
      http()->propagate_trace(
        $root,
        'https://example.com/',
        sub ($name, @value) {
          return $headers{$name} if !@value;
          $headers{$name} = $value[0];
        }
      );
      return ($root, \%headers);
    }

    it 'adds no traceparent header by default' => sub {
      start({ traces_sample_rate => 1 });

      my (undef, $headers) = propagated();

      is_deeply [sort keys $headers->%*], [qw(baggage sentry-trace)];
    };

    it 'adds the traceparent header with propagate_traceparent' => sub {
      start({ traces_sample_rate => 1, propagate_traceparent => 1 });

      my ($root, $headers) = propagated();

      is_deeply $headers,
        {
          'sentry-trace' => join('-', $root->trace_id, $root->span_id, 1),
          baggage        => $headers->{baggage},
          traceparent => join('-', '00', $root->trace_id, $root->span_id, '01'),
        };
    };

    it 'marks a trace not sampled in the traceparent header' => sub {
      start({ traces_sample_rate => 0, propagate_traceparent => 1 });

      my ($root, $headers) = propagated();

      is_deeply $headers,
        {
          'sentry-trace' => join('-', $root->trace_id, $root->span_id, 0),
          baggage        => $headers->{baggage},
          traceparent => join('-', '00', $root->trace_id, $root->span_id, '00'),
        };
    };

    it 'adds it only to requests to the trace_propagation_targets' => sub {
      start({
        traces_sample_rate        => 1,
        propagate_traceparent     => 1,
        trace_propagation_targets => ['other.example.com'],
      });

      my (undef, $headers) = propagated();

      is_deeply $headers, {};
    };
  };

  describe 'failed requests' => sub {
    my $sentry;

    # A response to a request with credentials in its headers
    sub respond (
      $status,
      $url = 'https://api.example.com/v1/items?token=a&page=2',
      $method = 'GET'
    ) {
      my $http    = http();
      my $request = $http->request($method => $url);
      $http->record_response(
        undef, $request,
        status    => $status,
        body_size => 12,
        for_event => sub {
          return (
            # The trace headers are the SDK's, wherever a client has them
            request_headers => {
              Authorization  => 'Bearer secret',
              Accept         => 'application/json',
              'Sentry-Trace' =>
                '0123456789abcdef0123456789abcdef-0123456789abcdef-1',
              Baggage     => 'sentry-release=1.0',
              traceparent =>
                '00-0123456789abcdef0123456789abcdef-0123456789abcdef-01',
            },
            response_headers =>
              { 'Content-Type' => 'text/plain', 'Set-Cookie' => 'sid=1' },
            hint => { request => 'the request', response => 'the response' },
          );
        },
      );
    }

    # Personal data only with send_default_pii, as in spans: the URL as
    # they record it, without the values of the query
    it 'captures one by default, without headers and query values' => sub {
      $sentry = start();

      respond(500);

      my $event = $sentry->last_event;
      is_deeply [$event->{request}, $event->{contexts}{response}],
        [
          {
            method       => 'GET',
            url          => 'https://api.example.com/v1/items',
            query_string => 'token=[Filtered]&page=[Filtered]',
          },
          { type => 'response', status_code => 500, body_size => 12 },
        ];
    };

    # One backend failing or throttling makes the same error wherever it is
    # called, on whichever path: one issue per backend and status. Paths
    # with names (e.g. /articles/news/2026) are no ids to mask.
    it 'groups server errors and 429 by server and status' => sub {
      $sentry = start();

      respond(502, 'https://api.example.com/v1/items/42?page=2');
      respond(502, 'https://api.example.com/v1/articles/news/2026', 'POST');
      respond(500, 'https://api.example.com/v1/items/42');
      respond(502, 'http://api.example.com:8080/v1/items/42');

      is_deeply [map { $_->{fingerprint} } $sentry->events->@*],
        [
          ['HTTPClientError', 'https://api.example.com',     '502'],
          ['HTTPClientError', 'https://api.example.com',     '502'],
          ['HTTPClientError', 'https://api.example.com',     '500'],
          ['HTTPClientError', 'http://api.example.com:8080', '502'],
        ];
    };

    # Throttling is the backend's, too
    it 'groups 429 by server and status, as the title says' => sub {
      $sentry = start({ failed_request_status_codes => [429] });

      respond(429, 'https://api.example.com/v1/items/42');

      my $event = $sentry->last_event;
      is_deeply [$event->{fingerprint},
        $event->{exception}{values}[0]{value}],
        [
          ['HTTPClientError', 'https://api.example.com', '429'],
          'HTTP Client Error with status code: 429 from https://api.example.com'
        ];
    };

    # However a URL names it: one server, one issue
    it 'groups by the server in lower case, without default port' => sub {
      $sentry = start();

      respond(502, 'HTTPS://API.Example.com:443/v1/items');
      respond(502, 'http://api.example.com:80/v1/items');
      respond(502, 'https://api.example.com:8443/v1/items');

      is_deeply [map { $_->{fingerprint} } $sentry->events->@*],
        [
          ['HTTPClientError', 'https://api.example.com',      '502'],
          ['HTTPClientError', 'http://api.example.com',       '502'],
          ['HTTPClientError', 'https://api.example.com:8443', '502'],
        ];
    };

    # Other statuses (e.g. a 404 or 400 asked for) are mostly the caller's
    # mistake, of an endpoint: grouped by it, ids of its path as "*" also
    # with send_default_pii. As up to 2.1.3: their issues go on.
    it 'groups other statuses by method, server, path and status' => sub {
      $sentry = start({
        failed_request_status_codes => [[400, 499]], send_default_pii => 1 });

      respond(404, 'https://api.example.com/v1/items/42?page=2');
      respond(404, 'https://api.example.com/v1/items/43', 'delete');
      respond(400, 'https://api.example.com');

      is_deeply [map { $_->{fingerprint} } $sentry->events->@*],
        [
          [
            'HTTPClientError',         'GET',
            'https://api.example.com', '/v1/items/*',
            '404'
          ],
          [
            'HTTPClientError',         'DELETE',
            'https://api.example.com', '/v1/items/*',
            '404'
          ],
          ['HTTPClientError', 'GET', 'https://api.example.com', '/', '400'],
        ];
    };

    # Titles of issues show the exception: they name what the issue groups,
    # issues of different backends must not look the same
    it_each 'names {what} in the exception, without credentials' => [
      {
        what   => 'the server of a server error',
        status => 502,
        value  =>
          'HTTP Client Error with status code: 502 from https://api.example.com:8443',
      },
      {
        what   => 'the request of a client error',
        status => 404,
        value  => 'HTTP Client Error with status code: 404 for GET '
          . 'https://api.example.com:8443/v1/reset/*/items',
      },
    ] => sub ($row) {
      $sentry = start({ failed_request_status_codes => [404, 502] });

      respond($row->{status}, URL);

      is_matching $sentry->last_event->{exception},
        {
          values => [{
            type       => 'HTTPClientError',
            value      => $row->{value},
            mechanism  => { type   => 'auto.http.test', handled  => true },
            stacktrace => { frames => anything(),       snapshot => true },
          }]
        };
    };

    # The event loop's stack would not show the code that sent it
    it 'captures an asynchronous one without its frames without stack' =>
      sub {
        $sentry = start();
        my $request = Sentry::Instrumentation::HttpClient::Request->new(
          method        => 'GET',
          url           => Sentry::Internal::URL->parse('https://example.com/'),
          requested_url => 'https://example.com/',
          asynchronous  => !!1,
        );

        http()->record_response(undef, $request, status => 502);

        is_deeply $sentry->last_event->{exception},
        {
          values => [{
            type  => 'HTTPClientError',
            value =>
            'HTTP Client Error with status code: 502 from https://example.com',
            mechanism => { type => 'auto.http.test', handled => true },
          }]
        };
      };

    # Retries and requests fanning out to a failing backend: the first
    # failure of the request served is its event, the others are in its
    # breadcrumbs
    it 'captures a failure once per unit of work' => sub {
      $sentry = start();

      Sentry::SDK->with_isolation_scope(sub ($) {
        respond(502, 'https://api.example.com/v1/items/1');
        respond(502, 'https://api.example.com/v1/items/2');
        respond(503, 'https://api.example.com/v1/items/1');
        respond(502, 'https://other.example.com/');
      });
      Sentry::SDK->with_isolation_scope(sub ($) {
        respond(502, 'https://api.example.com/v1/items/3');
      });

      is_deeply [
        [
          map { [$_->{request}{url}, $_->{contexts}{response}{status_code}] }
            $sentry->events->@*
        ],
        $sentry->discarded_events
        ],
        [
          [
            ['https://api.example.com/v1/items/1', 502],
            ['https://api.example.com/v1/items/1', 503],
            ['https://other.example.com/',         502],
            ['https://api.example.com/v1/items/3', 502],
          ],
          [{ reason => 'event_processor', category => 'error', quantity => 1 }]
        ];
    };

    # Each starts a unit of work, as with_isolation_scope does
    it_each 'captures a failure once per block of {name}' => [
      {
        name => 'continue_trace',
        run  => sub ($code) {
          Sentry::SDK->continue_trace({}, $code);
        }
      },
      {
        name => 'new_trace',
        run  => sub ($code) {
          Sentry::SDK->new_trace($code);
        }
      },
    ] => sub ($row) {
      $sentry = start();

      $row->{run}->(sub ($) {
        respond(502, 'https://api.example.com/v1/items/1');
        respond(502, 'https://api.example.com/v1/items/2');
      });
      $row->{run}->(sub ($) {
        respond(502, 'https://api.example.com/v1/items/3');
      });

      is_deeply [map { $_->{request}{url} } $sentry->events->@*],
        [
          'https://api.example.com/v1/items/1',
          'https://api.example.com/v1/items/3'
        ];
    };

    # What runs after the response (e.g. a cleanup) is the request's still
    it 'captures a failure once per request, also after its end' => sub {
      $sentry = start();

      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = Sentry::Instrumentation::Web::Request->begin(
          name   => 'GET /items',
          source => Sentry::Internal::TransactionSource::ROUTE
        );
        respond(502, 'https://api.example.com/v1/items/1');
        $request->finish(502);
        respond(502, 'https://api.example.com/v1/items/2');
      });

      is_deeply [
        [map { $_->{request}{url} } $sentry->events->@*],
        $sentry->discarded_events
        ],
        [
          ['https://api.example.com/v1/items/1'],
          [{ reason => 'event_processor', category => 'error', quantity => 1 }]
        ];
    };

    # Without client nothing is captured: nothing to count either
    it 'counts nothing without client' => sub {
      $sentry = start();
      my $client = Sentry::Scope->get_client;

      Sentry::SDK->with_isolation_scope(sub ($scope) {
        $scope->set_client(Sentry::Client::NoOp->new);
        respond(502);
        $scope->set_client($client);
        respond(502);
      });

      is_deeply [
        [map { $_->{contexts}{response}{status_code} } $sentry->events->@*],
        $sentry->discarded_events
        ],
        [[502], []];
    };

    # The first decides for the unit of work, as sampling would: dropped,
    # the unit of work reports no failure of that server and status
    it 'lets before_send decide on the first alone' => sub {
      $sentry = start({ before_send => sub ($, $) {undef} });

      Sentry::SDK->with_isolation_scope(sub ($) {
        respond(502, 'https://api.example.com/v1/health');
        respond(502, 'https://api.example.com/v1/items');
      });

      is_deeply [$sentry->events, $sentry->discarded_events],
        [
          [],
          [
            { reason => 'before_send',     category => 'error', quantity => 1 },
            { reason => 'event_processor', category => 'error', quantity => 1 },
          ]
        ];
    };

    # A script or daemon without units of work would report a failure once
    # for good
    it 'captures every failure outside of units of work' => sub {
      $sentry = start();

      respond(502);
      respond(502);

      is_deeply [
        [map { $_->{contexts}{response}{status_code} } $sentry->events->@*],
        $sentry->discarded_events
        ],
        [[502, 502], []];
    };

    it 'lets before_send replace the fingerprint' => sub {
      $sentry = start({
        before_send => sub ($event, $) {
          $event->{fingerprint} = ['mine'];
          return $event;
        },
      });

      respond(500);

      is_deeply $sentry->last_event->{fingerprint}, ['mine'];
    };

    it 'captures none with capture_failed_requests off' => sub {
      $sentry = start({ capture_failed_requests => 0 });

      respond(500);

      is_deeply $sentry->events, [];
    };

    it 'captures one with headers and query with send_default_pii' => sub {
      my %hint;
      $sentry = start({
        send_default_pii => 1,
        before_send      => sub ($event, $hint) {
          %hint = $hint->%{qw(request response)};
          return $event;
        },
      });

      respond(503);

      my $event = $sentry->last_event;
      is_matching [
        $event->@{qw(level exception request)},
        $event->{contexts}{response},
        \%hint
        ],
        [
          'error',
          {
            values => [{
              type  => 'HTTPClientError',
              value =>
              'HTTP Client Error with status code: 503 from https://api.example.com',
              mechanism  => { type   => 'auto.http.test', handled  => true },
              stacktrace => { frames => anything(),       snapshot => true },
            }]
          },
          {
            method       => 'GET',
            url          => 'https://api.example.com/v1/items',
            query_string => 'token=[Filtered]&page=2',
            headers      =>
            { Authorization => '[Filtered]', Accept => 'application/json' },
          },
          {
            type        => 'response',
            status_code => 503,
            body_size   => 12,
            headers     =>
            { 'Content-Type' => 'text/plain', 'Set-Cookie' => '[Filtered]' },
          },
          { request => 'the request', response => 'the response' }
        ];
    };

    it_each 'takes {name} as failed_request_status_codes' => [
      { name => 'a code', codes => [404], captured => [404] },
      {
        name     => 'a range',
        codes    => [[400, 404]],
        captured => [400, 401, 404]
      },
      {
        name     => 'both',
        codes    => [401, [500, 502]],
        captured => [401, 500, 502]
      },
    ] => sub ($row) {
      my ($codes, $captured) = $row->@{qw(codes captured)};
      $sentry = start({
        capture_failed_requests     => 1,
        failed_request_status_codes => $codes,
      });

      respond($_) for 200, 399, 400, 401, 404, 405, 500, 502, 503;

      is_deeply [map { $_->{contexts}{response}{status_code} }
          $sentry->events->@*], $captured;
    };

    it 'captures only those to failed_request_targets' => sub {
      $sentry = start({
        capture_failed_requests => 1,
        failed_request_targets  => ['other.example.com', qr{/v2/}],
      });

      respond(500);
      respond(500, 'https://other.example.com/');
      respond(500, 'https://api.example.com/v2/items');

      is_deeply [map { $_->{request}{url} } $sentry->events->@*],
        ['https://other.example.com/', 'https://api.example.com/v2/items'];
    };

    # As trace_propagation_targets: what the scrubbing hides still counts
    it 'matches failed_request_targets against the URL requested' => sub {
      $sentry = start({
        capture_failed_requests => 1,
        failed_request_targets  => [qr{/orders/[0-9a-f]{12}\b}],
      });

      respond(500, 'https://api.example.com/orders/0123456789ab');

      is_deeply [map { $_->{request}{url} } $sentry->events->@*],
        ['https://api.example.com/orders/*'];
    };
  };
};

describe 'options of failed requests' => sub {
  it_each 'rejects {name} as failed_request_status_codes' => [
    { name => 'a code below 100',     codes => [99] },
    { name => 'a code above 599',     codes => [600] },
    { name => 'a range of one',       codes => [[500]] },
    { name => 'a range backwards',    codes => [[502, 500]] },
    { name => 'a code not in a list', codes => '500' },
    { name => 'a range of no codes',  codes => [['a', 599]] },
  ] => sub ($row) {
    my $codes = $row->{codes};
    like
      dies { Sentry::Options->new({ failed_request_status_codes => $codes }) },
      qr/\AInvalid option failed_request_status_codes/;
  };
};

runtests;
