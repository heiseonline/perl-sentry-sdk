use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use HTTP::Tiny;
use Local::HttpServer;
use Local::Options qw(with_options);
use Local::Recorded
  qw(attributes_of breadcrumbs http_attributes sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Client;
use Sentry::Integration::HttpTiny;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Internal::Transport::Connection;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Request;
use Sentry::Internal::Transport::Delivery::HttpTiny;

# The proxy of the developer's machine must not get in the way
delete @ENV{
  qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY),
  qw(no_proxy NO_PROXY)
};

use constant OK =>
  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

# The spans of the root as [op, name, attributes, status, origin]
sub spans ($root) {
  return [
    map { [
      $_->{attributes}{'sentry.op'}, $_->{name},
      attributes_of($_),             $_->{status},
      $_->{attributes}{'sentry.origin'}
    ] }
    grep { ($_->{parent_span_id} // '') eq $root->span_id } sent_spans()->@*
  ];
}

sub header ($request, $name) {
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
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        dsn                => 'https://public@o42.ingest.example.com/1',
        release            => '1.0',
        traces_sample_rate => 1,
        integrations       => [$integration],
        transport          => Sentry::Transport::Memory->new,
      }
    ));
    $integration->setup_once;

    $span = start_root_span();
  };

  after each => sub { $clock->unfreeze };

  it 'records a request as span and breadcrumb' => sub {
    my $server = Local::HttpServer->start(
      "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
    my $url = $server->url('/a');
    $url =~ s{://}{://user:secret@};

    my $response = HTTP::Tiny->new->get("$url?token=abc&page=2#frag");
    $server->requests;

    my $data = {
      url                         => $server->url('/a'),
      'http.query'                => 'token=[Filtered]&page=2',
      'http.request.method'       => 'GET',
      'http.response.status_code' => 404,
    };
    is_deeply [$response->{status}, spans($span), breadcrumbs()],
      [
        404,
        [[
          'http.client',
          'GET ' . $server->url('/a'),
          http_attributes($data, 'http.response.body.size' => 0),
          'error', 'auto.http.http_tiny'
        ]],
        [{
          timestamp => EPOCH,
          type      => 'http',
          category  => 'http',
          data      => $data
        }]
      ];
  };

  it 'records a request that got no response as internal error' => sub {
    my $server = Local::HttpServer->start(OK);
    my $url    = $server->url('/');
    $server->stop;

    my $response = HTTP::Tiny->new(timeout => 2)->post($url);

    my $data = { url => $url, 'http.request.method' => 'POST' };
    is_deeply [$response->{status}, spans($span), breadcrumbs()],
      [
        599,
        [[
          'http.client',          "POST $url",
          http_attributes($data), 'error',
          'auto.http.http_tiny'
        ]],
        [{
          timestamp => EPOCH,
          type      => 'http',
          category  => 'http',
          data      => $data
        }]
      ];
  };

  it 'records a redirect chain as one request' => sub {
    my $target = Local::HttpServer->start(OK);
    my $server
      = Local::HttpServer->start("HTTP/1.1 302 Found\r\nLocation: "
        . $target->url('/b')
        . "\r\nContent-Length: 0\r\n\r\n");

    my $response = HTTP::Tiny->new->get($server->url('/a'));

    is_deeply [
      $response->{status},
      [map { $_->[1], $_->[3] } spans($span)->@*],
      scalar $server->requests->@*,
      scalar $target->requests->@*
      ],
      [200, ['GET ' . $server->url('/a'), 'ok'], 1, 1];
  };

  describe 'trace propagation' => sub {
    it 'adds the headers to a copy of the options' => sub {
      my $server  = Local::HttpServer->start(OK);
      my $options = { headers => { Baggage => 'other=1' } };
      my $http
        = HTTP::Tiny->new(default_headers => { baggage => 'ignored=1' });

      $http->get($server->url('/'), $options);

      my ($request) = $server->requests->@*;
      my ($child)   = grep { !$_->{is_segment} } sent_spans()->@*;
      is_deeply [
        header($request, 'sentry-trace'),
        header($request, 'baggage') =~ /\A(other=1),sentry-/ ? $1 : undef,
        $options
        ],
        [
          join('-', $span->trace_id, $child->{span_id}, 1),
          'other=1',
          { headers => { Baggage => 'other=1' } }
        ];
    };

    it 'keeps the baggage of the default headers' => sub {
      my $server = Local::HttpServer->start(OK);

      HTTP::Tiny->new(default_headers => { Baggage => 'other=1' })
        ->get($server->url('/'));

      like header($server->requests->[0], 'baggage'), qr/\Aother=1,sentry-/;
    };

    it 'adds them only to requests to matching URLs of a redirect chain' =>
      sub {
        my $target = Local::HttpServer->start(OK);
        my $server
        = Local::HttpServer->start("HTTP/1.1 302 Found\r\nLocation: "
          . $target->url('/b')
          . "\r\nContent-Length: 0\r\n\r\n");
        with_options(Sentry::Scope->get_client,
          trace_propagation_targets => [$server->url('/')]);

        HTTP::Tiny->new->get($server->url('/a'));

        is_deeply [
          map { defined header($_->requests->[0], 'sentry-trace') } $server,
          $target
        ],
        [!!1, !!0];
      };
  };

  it 'leaves the requests of the SDK to Sentry alone' => sub {
    my $server = Local::HttpServer->start(OK);
    my $url    = $server->url('/api/1/envelope/');
    my $sender
      = Sentry::Internal::Transport::Delivery::HttpTiny->new(
        connection => Sentry::Internal::Transport::Connection->new(url => $url)
      );

    $sender->send(Sentry::Internal::Transport::Request->new(
      url         => $url,
      headers     => { 'X-Sentry-Auth' => 'Sentry sentry_key=key' },
      body        => 'envelope',
      envelope    => 'not used',
      on_response => sub (@) { },
    ));

    is_deeply [
      spans($span), breadcrumbs(),
      header($server->requests->[0], 'sentry-trace')
      ],
      [[], [], undef];
  };

  it 'records nothing without the integration' => sub {
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
      _options => {
        default_integrations => 0,
        transport            => Sentry::Transport::Memory->new
      }
    ));
    my $server = Local::HttpServer->start(OK);

    HTTP::Tiny->new->get($server->url('/'));

    is_deeply [
      spans($span), breadcrumbs(),
      header($server->requests->[0], 'sentry-trace')
      ],
      [[], [], undef];
  };

  it 'croaks at the caller on wrong arguments, as without the SDK' => sub {
    my $line  = __LINE__ + 1;
    my $error = eval { HTTP::Tiny->new->request('GET'); 1 } ? undef : $@;

    like $error, qr/\AUsage: .* at \Q${\ __FILE__}\E line $line\.\n\z/s;
  };
};

runtests;
