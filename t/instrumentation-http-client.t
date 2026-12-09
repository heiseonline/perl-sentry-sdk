use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Recorded qw(breadcrumbs sent_spans start_root_span);
use Local::Match    qw(is_matching anything);
use Sentry::Instrumentation::HttpClient ();
use Sentry::Internal::JSON              qw(true);
use Sentry::Options                     ();
use Sentry::SDK                         ();
use Sentry::Test                        ();
use Sentry::Test::Clock                 ();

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

  describe 'request()' => sub {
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
              . '?token=[Filtered]&page=2'
              . '#access_token=[Filtered]&state=1',
              'http.query'          => '?token=[Filtered]&page=2',
              'http.request.method' => 'GET',
              'server.address'      => 'api.example.com',
              'server.port'         => 8443,
            },
          },
          {
            url          => 'https://api.example.com:8443/v1/reset/*/items',
            'http.query' => '?token=[Filtered]&page=2',
            'http.request.method' => 'GET',
          }
        ];
      };

    it 'keeps ids and tokens of the path with send_default_pii' => sub {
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
      start();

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
    # $seconds, and the line the request started at
    my $source = sub ($seconds, %options) {
      start({ traces_sample_rate => 1, %options });
      start_root_span();
      my $span
        = Sentry::SDK->start_span({ name => 'GET https://example.com/a' });
      my $http    = http();
      my $line    = __LINE__ + 1;
      my $request = $http->request(GET => 'https://example.com/a');
      $clock->advance($seconds);
      $http->record_response($span, $request, status => 200);
      $span->end;

      my ($sent) = grep { $_->{span_id} eq $span->span_id } sent_spans()->@*;
      my %attributes = $sent->{attributes}->%*;
      return { map { ($_ => $attributes{$_}) }
        grep {/^code\./} keys %attributes }, $line;
    };

    it 'names the code that sent a slow request' => sub {
      my ($attributes, $line) = $source->(0.2);

      is_deeply $attributes,
        {
          'code.file.path'     => 't/instrumentation-http-client.t',
          'code.line.number'   => $line,
          'code.function.name' => 'main::__ANON__',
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
    sub respond ($status,
      $url = 'https://api.example.com/v1/items?token=a&page=2') {
      my $http    = http();
      my $request = $http->request(GET => $url);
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

    # One backend failing makes the same error at every place calling it:
    # one issue per target and kind of failure, not per calling code
    it 'groups by method, server, path and status' => sub {
      $sentry = start({ failed_request_status_codes => [[400, 599]] });

      respond(502, 'https://api.example.com/v1/items/42?page=2');
      respond(502, 'https://api.example.com/v1/items/43');
      respond(500, 'https://api.example.com/v1/items/42');
      respond(404, 'http://api.example.com:8080/v1/items/42');

      my $target
        = ['HTTPClientError', 'GET', 'https://api.example.com', '/v1/items/*'];
      is_deeply [map { $_->{fingerprint} } $sentry->events->@*],
        [
          [$target->@*, '502'],
          [$target->@*, '502'],
          [$target->@*, '500'],
          [
            'HTTPClientError',             'GET',
            'http://api.example.com:8080', '/v1/items/*',
            '404'
          ],
        ];
    };

    it 'groups ids of the path together also with send_default_pii' => sub {
      $sentry = start({ send_default_pii => 1 });

      respond(500, 'https://api.example.com/v1/users/7/orders/3f9a1c2b');

      is_deeply $sentry->last_event->{fingerprint},
        [
          'HTTPClientError',         'GET',
          'https://api.example.com', '/v1/users/*/orders/*',
          '500'
        ];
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
              type       => 'HTTPClientError',
              value      => 'HTTP Client Error with status code: 503',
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
