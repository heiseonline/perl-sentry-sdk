use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::HttpServer;
use Local::Options    qw(with_options);
use Local::HttpStatus qw(HTTP_CREATED HTTP_OK);
use Local::Recorded
  qw(attributes_of breadcrumbs http_attributes sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use HTTP::Request;
use Mock::LWP::UserAgent;
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::LwpUserAgent;
use Sentry::Internal::JSON qw(encode_json);
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

# The spans sent but the root, in the order they ended
sub children () {
  return [grep { !$_->{is_segment} } sent_spans()->@*];
}

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

sub breadcrumb ($data, $level = 'info') {
  return {
    timestamp => EPOCH,
    type      => 'http',
    category  => 'http',
    level     => $level,
    data      => $data
  };
}

describe 'Sentry::Integration::LwpUserAgent' => sub {
  my $clock;
  my $http;
  my $integration;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    $integration = Sentry::Integration::LwpUserAgent->new;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      options => {
        integrations       => [$integration],
        traces_sample_rate => 1,
        transport          => Sentry::Transport::Memory->new,
      }
    ));

    $integration->setup_once;

    $http = Mock::LWP::UserAgent->new(next_status_code => HTTP_CREATED);
  };

  after each => sub { $clock->unfreeze };

  # LWP answers it with 400 itself; the SDK must not die in the call
  it 'leaves a request without method to LWP' => sub {
    my $response
      = $http->request(HTTP::Request->new(undef, 'http://example.com/'));

    is_deeply [$response->code, breadcrumbs()], [400, []];
  };

  it 'sets request information as breadcrumb item' => sub {
    $http->get('http://example.com/');

    is_deeply breadcrumbs(),
      [
        breadcrumb({
          url                         => 'http://example.com/',
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED,
        })
      ];
  };

  it 'sets the Sentry-Trace request header' => sub {
    start_root_span();

    $http->get('http://example.com/');

    like $http->requests->[0]->header('Sentry-Trace'),
      qr{\A [a-z0-9]{32} - [a-z0-9]{16} - 1 \z}xms;
  };

  describe 'trace_propagation_targets' => sub {
    my $sentry_trace_header_for = sub ($url) {
      start_root_span();
      $http->get($url);
      return defined $http->requests->[-1]->header('Sentry-Trace');
    };

    # How targets match: t/sentry-tracing-propagation-targets.t
    it 'adds the header only for matching URLs' => sub {
      with_options(Sentry::Scope->get_client,
        trace_propagation_targets =>
          ['api.example.com', qr{^https://internal\.}]);

      is_deeply [
        map { $sentry_trace_header_for->($_) } 'http://api.example.com/x',
        'https://internal.example.org/',
        'http://example.com/'
        ],
        [!!1, !!1, !!0];
    };

    it 'adds no header without a client' => sub {
      Sentry::Scope->get_global_scope->set_client(undef);

      ok !$sentry_trace_header_for->('http://api.example.com/x');
    };
  };

  # Sentry's own scrubber would replace the whole URL if its query had an
  # escaped placeholder
  it 'records the query apart from the URL, both without credentials' => sub {
    start_root_span();

    $http->get('https://user:pass@example.com/a?token=abc&page=2#frag');

    my $data = {
      url                         => 'https://example.com/a',
      'http.query'                => '?token=[Filtered]&page=[Filtered]',
      'http.request.method'       => 'GET',
      'http.response.status_code' => HTTP_CREATED,
    };
    my ($child) = children()->@*;
    is_deeply [breadcrumbs(), $child->{name}, attributes_of($child)],
      [
        [breadcrumb($data)],
        'GET https://example.com/a',
        http_attributes(
          $data,
          'url.full' =>
          'https://example.com/a?token=[Filtered]&page=[Filtered]#frag'
        )
      ];
  };

  it 'records the length of the response on the span' => sub {
    start_root_span();
    push $http->responses->@*,
      HTTP::Response->new(200, 'OK', ['Content-Length' => 5], 'hello');

    $http->get('http://example.com/');

    my $data = {
      url                         => 'http://example.com/',
      'http.request.method'       => 'GET',
      'http.response.status_code' => HTTP_OK,
      'http.response.body.size'   => 5,
    };
    is_deeply [attributes_of(children()->[0]), breadcrumbs()],
      [http_attributes($data), [breadcrumb($data)]];
  };

  # As parsed from the status line
  it 'records the status code as number' => sub {
    start_root_span();
    $http->next_status_code('201');

    $http->get('http://example.com/');

    my $data = {
      url                         => 'http://example.com/',
      'http.request.method'       => 'GET',
      'http.response.status_code' => 201,
    };
    sent_spans();
    my $sent
      = Sentry::Internal::Client::Cores->current->transport->spans->[0];
    is encode_json([
      breadcrumbs(), $sent->{attributes}{'http.response.status_code'}
      ]),
      encode_json([[breadcrumb($data)], { type => 'integer', value => 201 }]);
  };

  it 'records serializable span attributes' => sub {
    start_root_span();

    $http->get('http://example.com/');

    is_deeply [
      map { $_->{attributes}{'sentry.op'}, attributes_of($_), $_->{status} }
        children()->[0]
      ],
      [
        'http.client',
        {
          'url.full'                  => 'http://example.com/',
          'server.address'            => 'example.com',
          'server.port'               => 80,
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED,
          'sentry.status_code'        => '201',
        },
        'ok'
      ];
  };

  it 'records each request of a redirect chain' => sub {
    start_root_span();
    $http->responses([
      HTTP::Response->new(302, 'Found', [Location => 'http://example.com/b']),
      HTTP::Response->new(HTTP_OK),
    ]);

    $http->get('http://example.com/a');

    is_deeply [map { $_->{name} } children()->@*],
      ['GET http://example.com/a', 'GET http://example.com/b'];
  };

  # https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/:
  # integrations exclude requests matching the DSN, whoever sends them
  it 'leaves requests to the endpoints of the DSN alone' => sub {
    my $client = with_options(Sentry::Scope->get_client,
      dsn => 'https://public@example.com/1');
    start_root_span();
    push $http->responses->@*, HTTP::Response->new(500, 'Oops');

    $http->post('https://example.com/api/1/envelope/', Content => '{}');

    is_deeply [
      children(),
      breadcrumbs(),
      scalar $http->requests->[0]->header('sentry-trace'),
      Sentry::Internal::Client::Cores->of($client)->transport->events
      ],
      [[], [], undef, []];
  };

  it 'captures a failed request with capture_failed_requests' => sub {
    my %hint;
    my $client = with_options(
      Sentry::Scope->get_client,
      send_default_pii => 1,
      before_send      => sub ($event, $hint) { %hint = $hint->%*; $event },
    );
    push $http->responses->@*,
      HTTP::Response->new(500, 'Oops', ['Set-Cookie' => 'sid=1']);

    my $response
      = $http->get('http://example.com/a?page=2', Authorization => 'Bearer x');

    my ($event)
      = Sentry::Internal::Client::Cores->of($client)->transport->events->@*;
    is_deeply [
      $event->{request}, $event->{contexts}{response},
      $hint{request},    $hint{response}
      ],
      [
        {
          method       => 'GET',
          url          => 'http://example.com/a',
          query_string => 'page=2',
          headers      => { Authorization => '[Filtered]' },
        },
        {
          type        => 'response',
          status_code => 500,
          headers     => { 'Set-Cookie' => '[Filtered]' },
        },
        $http->requests->[0],
        $response
      ];
  };

  it 'masks tokens joined by ":" in the path everywhere it records' => sub {
    my $client = Sentry::Scope->get_client;
    start_root_span();
    push $http->responses->@*, HTTP::Response->new(500, 'Oops');

    $http->get('http://example.com/api/developer/'
        . '2:a1B2c3D4e5F6g7H8i9J0kL:Zy9Xw8Vu7Ts6Rq5Po4Nm3/user');

    my $data = {
      url                         => 'http://example.com/api/developer/*/user',
      'http.request.method'       => 'GET',
      'http.response.status_code' => 500,
    };
    my ($child) = children()->@*;
    my ($event)
      = Sentry::Internal::Client::Cores->of($client)->transport->events->@*;
    is_deeply [
      $child->{name}, attributes_of($child),
      breadcrumbs(),  $event->{request}
      ],
      [
        "GET $data->{url}",
        http_attributes($data),
        [breadcrumb($data, 'error')],
        { method => 'GET', url => $data->{url} }
      ];
  };

  # Only responses of a server are failed requests (the spec's HTTP client
  # errors), not the 500 LWP makes up for a connection error
  it 'records a request that got no response as internal error' => sub {
    my $client = Sentry::Scope->get_client;
    start_root_span();
    my $server = Local::HttpServer->start;
    my $url    = $server->url('/');
    $server->stop;

    my $response = LWP::UserAgent->new(timeout => 2)->get($url);

    my $data = { url => $url, 'http.request.method' => 'GET' };
    my ($child) = children()->@*;
    is_deeply [
      $response->code,
      scalar $response->header('Client-Warning'),
      attributes_of($child),
      $child->{status},
      breadcrumbs(),
      Sentry::Internal::Client::Cores->of($client)->transport->events
      ],
      [
        500,
        'Internal response',
        http_attributes($data),
        'error',
        [{
          timestamp => EPOCH,
          type      => 'http',
          category  => 'http',
          data      => $data
        }],
        []
      ];
  };

  it 'ends the span and rethrows when the request dies' => sub {
    start_root_span();
    $http->die_with("connection exploded\n");

    my $error = do {
      local $@;
      eval { $http->get('http://example.com/') };
      $@;
    };

    my ($child) = children()->@*;
    is_deeply [$error, $child->{status}, defined $child->{end_timestamp}],
      ["connection exploded\n", 'error', 1];
  };

  describe 'trace propagation' => sub {
    my $trace_headers = sub ($request) {
      return { map { ($_ => scalar $request->header($_)) }
          qw(sentry-trace baggage) };
    };

    before each => sub {
      Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
        options => {
          dsn                => 'https://public@o42.ingest.example.com/1',
          release            => '1.0',
          environment        => 'staging',
          traces_sample_rate => 1,
          integrations       => [$integration],
          transport          => Sentry::Transport::Memory->new,
        }
      ));
    };

    it 'continues the span of the request and passes on the trace' => sub {
      my $root = Sentry::Scope->get_current_scope->start_span({
        name        => 'GET /users/:id',
        parent_span => undef,
        attributes  => { 'sentry.segment.name.source' => 'route' },
      });

      $http->get('http://example.com/',
        baggage => 'other=1;prop, sentry-release=foreign,sentry-x=y');

      my ($child) = children()->@*;
      is_deeply $trace_headers->($http->requests->[0]),
        {
          'sentry-trace' => join('-', $root->trace_id, $child->{span_id}, 1),
          baggage        => 'other=1;prop,sentry-environment=staging'
          . ',sentry-org_id=42,sentry-public_key=public'
          . ',sentry-release=1.0'
          . sprintf(',sentry-sample_rand=%.6f',
            $root->propagation_context->sample_rand)
          . ',sentry-sample_rate=1,sentry-sampled=true'
          . ',sentry-trace_id='
          . $root->trace_id
          . ',sentry-transaction=GET%20%2Fusers%2F%3Aid',
        };
    };

    it 'leaves out transaction names made from URLs' => sub {
      Sentry::Scope->get_current_scope->start_span({
        name        => 'GET /users/42',
        parent_span => undef,
        attributes  => { 'sentry.segment.name.source' => 'url' },
      });

      $http->get('http://example.com/');

      unlike $http->requests->[0]->header('baggage'), qr/sentry-transaction/;
    };

    it 'passes on the trace of the isolation scope without span' => sub {
      my $context = Sentry::Scope->get_isolation_scope->propagation_context;

      $http->get('http://example.com/');

      is_deeply $trace_headers->($http->requests->[0]),
        {
          'sentry-trace' => join('-', $context->trace_id, $context->span_id),
          baggage        => 'sentry-environment=staging,sentry-org_id=42'
          . ',sentry-public_key=public,sentry-release=1.0'
          . sprintf(',sentry-sample_rand=%.6f', $context->sample_rand)
          . ',sentry-sample_rate=1,sentry-trace_id='
          . $context->trace_id,
        };
    };

    it 'adds no headers for other URLs' => sub {
      with_options(Sentry::Scope->get_client,
        trace_propagation_targets => ['api.example.com']);

      $http->get('http://example.com/', baggage => 'other=1');

      is_deeply $trace_headers->($http->requests->[0]),
        { 'sentry-trace' => undef, baggage => 'other=1' };
    };
  };

  it 'is inactive when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(options => { default_integrations => 0 }));

    $http->get('http://example.com/');

    is_deeply breadcrumbs(), [];
  };
};

runtests;
