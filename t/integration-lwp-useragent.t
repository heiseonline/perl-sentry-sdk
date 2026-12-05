use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Options    qw(set_options);
use Local::Recorded   qw(attributes_of sent_spans start_root_span);
use Local::HttpStatus qw(HTTP_CREATED HTTP_OK);
use Mock::LWP::UserAgent;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Integration::LwpUserAgent;
use Sentry::JSON qw(encode_json);
use Sentry::Test::Clock;
use Sentry::Transport::Memory;

# The spans sent but the root, in the order they ended
sub children () {
  return [grep { !$_->{is_segment} } sent_spans()->@*];
}

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

describe 'Sentry::Integration::LwpUserAgent' => sub {
  my $clock;
  my $http;
  my $integration;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    Sentry::Scope->_reset;
    $integration = Sentry::Integration::LwpUserAgent->new;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        integrations       => [$integration],
        traces_sample_rate => 1,
        transport          => Sentry::Transport::Memory->new,
      }
    ));

    $integration->setup_once;

    $http = Mock::LWP::UserAgent->new(next_status_code => HTTP_CREATED);
  };

  after each => sub { $clock->unfreeze };

  it 'adds a single breadcrumb' => sub {
    $http->get('http://example.com/');

    my @breadcrumbs = Sentry::Scope->get_isolation_scope->breadcrumbs->@*;
    is scalar @breadcrumbs, 1;
  };

  it 'sets request information as breadcrumb item' => sub {
    $http->get('http://example.com/');

    is_deeply(
      Sentry::Scope->get_isolation_scope->breadcrumbs,
      [{
        timestamp => EPOCH,
        type      => 'http',
        category  => 'http',
        data      => {
          url                         => 'http://example.com/',
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED,
        },
      }]
    );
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

    it 'adds the header only for matching URLs' => sub {
      set_options(
        Sentry::Scope->get_client,
        trace_propagation_targets => [
          'api.example.com',     'https://example.com/api',
          'https://example.org', qr{^https://internal\.}
        ]
      );

      is_deeply [
        map { $sentry_trace_header_for->($_) } 'http://api.example.com/x',
        'https://API.Example.com:8443/',
        'https://example.com/api',
        'https://example.com/api/v1',
        'https://EXAMPLE.org:443/any?query',
        'https://internal.example.org/',
        'http://third-party.example.net/?api.example.com',
        'http://api.example.com.example.net/',
        'https://example.com/apis',
        'http://example.com/api/',
        'https://example.com:8443/api/',
        'https://example.org.example.net/',
        'https://example.org@example.net/',
        'https://user@example.org.example.net/'
        ],
        [(!!1) x 6, (!!0) x 8];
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
      'http.query'                => 'token=[Filtered]&page=2',
      'http.request.method'       => 'GET',
      'http.response.status_code' => HTTP_CREATED,
    };
    my ($child) = children()->@*;
    is_deeply [
      Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data},
      $child->{name}, attributes_of($child),
      ],
      [$data, 'GET https://example.com/a', $data];
  };

  it 'records the length of the response on the span' => sub {
    start_root_span();
    push $http->responses->@*,
      HTTP::Response->new(200, 'OK', ['Content-Length' => 5], 'hello');

    $http->get('http://example.com/');

    is_deeply [
      children()->[0]{attributes}{'http.response_content_length'},
      Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data}
        {'http.response_content_length'}
      ],
      [5, undef];
  };

  # As parsed from the status line
  it 'records the status code as number' => sub {
    start_root_span();
    $http->next_status_code('201');

    $http->get('http://example.com/');

    sent_spans();
    my $sent = Sentry::Scope->get_client->transport->spans->[0];
    is encode_json([
      Sentry::Scope->get_isolation_scope->breadcrumbs->[-1]{data}
        {'http.response.status_code'},
      $sent->{attributes}{'http.response.status_code'},
      ]),
      '[201,{"type":"integer","value":201}]';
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
          url                         => 'http://example.com/',
          'http.request.method'       => 'GET',
          'http.response.status_code' => HTTP_CREATED,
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
        _options => {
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
      set_options(Sentry::Scope->get_client,
        trace_propagation_targets => ['api.example.com']);

      $http->get('http://example.com/', baggage => 'other=1');

      is_deeply $trace_headers->($http->requests->[0]),
        { 'sentry-trace' => undef, baggage => 'other=1' };
    };
  };

  it 'is inactive when the client does not use it' => sub {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => { default_integrations => 0 }));

    $http->get('http://example.com/');

    is_deeply(Sentry::Scope->get_isolation_scope->breadcrumbs, []);
  };
};

runtests;
