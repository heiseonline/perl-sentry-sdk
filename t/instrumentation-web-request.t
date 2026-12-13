use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Mock    qw(stub);
use Sentry::SDK;
use Sentry::Internal::TransactionSource;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;
use Sentry::Instrumentation::Web::Request qw(http_transaction_name);
use Sentry::Internal::Process             ();
use Sentry::Internal::Client::Scheduler   ();

{

  package Local::RequestData;
  use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

  sub method       ($self) {'POST'}
  sub url          ($self) {'https://example.com/users/1'}
  sub query_params ($self) { { page => 2, token => 'secret' } }
  sub query_string ($self) {'page=2&token=secret'}

  sub headers ($self) {
    return {
      Host            => 'example.com',
      'User-Agent'    => 'test',
      'X-Custom'      => 'custom',
      'Authorization' => 'Basic abc',
    };
  }
  sub body ($self, $scrubber) { $scrubber->body({ name => 'jane' }) }
  sub env  ($self)            { { SERVER_NAME => 'example.com' } }

  # A server's view: no body
  package Local::ServerData;
  use Sentry::Internal::Base 'Local::RequestData';

  sub body                ($self, $scrubber) {undef}
  sub outlives_frameworks ($self)            {1}

  # A framework's view, differing from the server's
  package Local::FrameworkData;
  use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

  sub method ($self)            {'GET'}
  sub url    ($self)            {'http://localhost/'}
  sub body   ($self, $scrubber) { $scrubber->body({ name => 'jane' }) }

  # URL, headers and environment as given
  package Local::GivenData;
  use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

  has method       => (default => 'GET');
  has url          => (default => 'https://example.com/');
  has headers      => (is      => 'lazy', default => sub { {} });
  has query_params => (is      => 'lazy', default => sub { {} });
  has env          => (is      => 'lazy', default => sub { {} });
}

my $transport;

sub sent () { $transport->events }

sub attribute ($span, $key) { $span->{attributes}{$key}{value} }

# The root spans sent, with what describes the request
sub summaries () {
  Sentry::SDK->flush;
  return [
    map { {
      name   => $_->{name},
      source => attribute($_, 'sentry.segment.name.source'),
      status => $_->{status},
      op     => attribute($_, 'sentry.op'),
    } } $transport->root_spans->@*
  ];
}

# Of the root span sent
sub request_attributes () {
  my $root = summaries() && $transport->root_spans->[0];
  return { map { ($_ => attribute($root, $_)) }
    grep {/\A(?:http\.request|url)\./} keys $root->{attributes}->%* };
}

sub begin (%args) {
  return Sentry::Instrumentation::Web::Request->begin(
    data   => Local::RequestData->new,
    name   => 'POST /users/1',
    source => Sentry::Internal::TransactionSource::URL,
    %args
  );
}

my $full_request = {
  url          => 'https://example.com/users/1',
  method       => 'POST',
  query_string => { page => 2, token => '[Filtered]' },
  headers      => {
    Host          => 'example.com',
    'User-Agent'  => 'test',
    'X-Custom'    => 'custom',
    Authorization => '[Filtered]',
  },
  data => { name        => 'jane' },
  env  => { SERVER_NAME => 'example.com' },
};

# What the root span of a request by Local::RequestData starts with
my %start_attributes = (
  'url.full'                       => 'https://example.com/users/1',
  'url.path'                       => '/users/1',
  'url.scheme'                     => 'https',
  'url.query'                      => 'page=2&token=[Filtered]',
  'http.request.method'            => 'POST',
  'http.request.header.host'       => ['example.com'],
  'http.request.header.user-agent' => ['test'],
  'user_agent.original'            => 'test',
);

describe 'Sentry::Instrumentation::Web::Request' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
  };

  after each => sub {
    Sentry::Internal::Process->reset_for_tests;
  };

  it 'sends its root span with name, source and HTTP status' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      begin()->set_name('POST /users/:id',
        Sentry::Internal::TransactionSource::ROUTE)->finish(201);
    });

    is_deeply summaries,
      [{
        name   => 'POST /users/:id',
        source => 'route',
        status => 'ok',
        op     => 'http.server',
      }];
  };

  # Spec: telemetry/spans/#attributes-at-span-start, "Attributes at Span Start"
  it 'starts its root span with what describes the request, scrubbed' => sub {
    my $attributes;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      $attributes = $request->span->get_attributes;
      $request->finish(200);
    });

    is_deeply $attributes,
      {
        'sentry.op'                  => 'http.server',
        'sentry.origin'              => 'auto.http',
        'sentry.segment.name.source' => 'url',
        %start_attributes,
      };
  };

  it 'masks mail addresses in name and URL without send_default_pii' => sub {
    my $serve = sub () {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        begin(
          data => Local::GivenData->new(
            url => 'https://example.com/users/jane@example.com/a%40b.org'
          ),
          name => 'GET /users/jane@example.com/a%40b.org',
        )->finish(200);
      });
      my $result = [summaries()->[0]{name}, request_attributes()];
      $transport->clear;
      return $result;
    };
    my $masked = $serve->();
    Sentry::SDK->init({
      transport          => $transport,
      traces_sample_rate => 1,
      send_default_pii   => 1,
    });

    is_deeply [$masked, $serve->()],
      [
        [
          'GET /users/*/*',
          {
            'url.full'            => 'https://example.com/users/*/*',
            'url.path'            => '/users/*/*',
            'url.scheme'          => 'https',
            'http.request.method' => 'GET',
          }
        ],
        [
          'GET /users/*/*',
          {
            'url.full' =>
            'https://example.com/users/jane@example.com/a%40b.org',
            'url.path'            => '/users/jane@example.com/a%40b.org',
            'url.scheme'          => 'https',
            'http.request.method' => 'GET',
          }
        ],
      ];
  };

  it 'filters mail addresses in the query without send_default_pii' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      begin(
        data => Local::GivenData->new(
          query_params => { to => 'jane@example.com', page => 2 }
        ),
        name => 'GET /',
      )->finish(200);
    });

    is_deeply request_attributes(),
      {
        'url.full'            => 'https://example.com/',
        'url.path'            => '/',
        'url.scheme'          => 'https',
        'url.query'           => 'page=2&to=[Filtered]',
        'http.request.method' => 'GET',
      };
  };

  # Spec: telemetry/spans/#ignorespans, evaluated when the span starts
  it 'is matched by ignore_spans on the request it starts with' => sub {
    Sentry::SDK->init({
      transport          => $transport,
      traces_sample_rate => 1,
      ignore_spans       => [{
        attributes => {
          'http.request.method' => 'POST',
          'url.query'           => 'token=[Filtered]',
        }
      }],
    });
    Sentry::Instrumentation::Web::Request->in_scopes(
      sub ($) { begin()->finish(200) });

    is_deeply [summaries, $transport->discarded_events],
      [[], [{ reason => 'ignored', category => 'span', quantity => 1 }]];
  };

  # The attributes it starts with, scrubbed; on top of them the request
  # unscrubbed, so that it can drop requests by any header. That stays in
  # the process.
  it 'gives traces_sampler the request' => sub {
    my @contexts;
    Sentry::SDK->init({
      transport      => $transport,
      traces_sampler => sub ($context) { push @contexts, $context; 0 },
    });
    Sentry::Instrumentation::Web::Request->in_scopes(
      sub ($) { begin()->finish(200) });
    my %attributes = (
      'sentry.op'                  => 'http.server',
      'sentry.origin'              => 'auto.http',
      'sentry.segment.name.source' => 'url',
      %start_attributes,
    );

    is_deeply \@contexts,
      [{
        %attributes,
        'url.full'                          => 'https://example.com/users/1',
        'url.query'                         => 'page=2&token=secret',
        'http.request.header.x-custom'      => ['custom'],
        'http.request.header.authorization' => ['Basic abc'],
        parent_sampled                      => undef,
        parent_sample_rate                  => undef,
        default_sample_rate                 => 0,
        transaction_context                 => {
          name     => 'POST /users/*',
          op       => 'http.server',
          source   => 'url',
          origin   => 'auto.http',
          data     => \%attributes,
          trace_id => $contexts[0]{transaction_context}{trace_id},
        },
      }];
  };

  it 'sends its root span when it ends, with the HTTP status' => sub {
    my $before;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      $before = scalar $transport->envelopes->@*;
      $request->finish(404);
    });

    my $root = $transport->root_spans->[0];
    is_deeply [
      $before, $root->{status},
      attribute($root, 'http.response.status_code')
      ],
      [0, 'error', 404];
  };

  # Clients may send any method: invented ones must not make names
  it 'names known HTTP methods, others as _OTHER' => sub {
    is_deeply [
      map { http_transaction_name($_, '/') }
        qw(GET get Post HEAD PUT DELETE CONNECT OPTIONS TRACE PATCH),
      'FOO',
      'QUERY',
      'G ET',
      '',
      undef
      ],
      [
        map {"$_ /"}
        qw(GET GET POST HEAD PUT DELETE CONNECT OPTIONS TRACE PATCH),
        qw(_OTHER _OTHER _OTHER GET GET)
      ];
  };

  # Integrations name a request ever more precisely as they learn what it
  # is; a router knows more than the component it calls
  describe 'renamed by an integration' => sub {
    my $renamed = sub ($first, $then) {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        begin()->set_name($first->@*)->set_name($then->@*)->finish(200);
      });
      return [map { [$_->@{qw(name source)}] } summaries->@*];
    };

    it 'keeps a route over a component' => sub {
      is_deeply $renamed->(
        ['GET /users/:id',   'route'],
        ['GET My::App#show', 'component']
        ),
        [['GET /users/:id', 'route']];
    };

    it 'keeps a component over a URL' => sub {
      is_deeply $renamed->(['GET My::App#show', 'component'],
        ['GET /users/*', 'url']), [['GET My::App#show', 'component']];
    };

    it 'takes a name of the same kind' => sub {
      is_deeply $renamed->(
        ['GET My::App#show',  'component'],
        ['GET My::App#login', 'component']
        ),
        [['GET My::App#login', 'component']];
    };

    it 'takes a route over a URL' => sub {
      is_deeply $renamed->(['GET /users/*', 'url'],
        ['GET /users/:id', 'route']), [['GET /users/:id', 'route']];
    };

    it 'keeps the name the application gave' => sub {
      is_deeply $renamed->(['GET Article', 'custom'],
        ['GET /users/:id', 'route']), [['GET Article', 'custom']];
    };
  };

  # Spec: telemetry/spans/#ignorespans decides at the start; a route known
  # only once a framework adopts the request is matched when it renames
  describe 'renamed to its route' => sub {
    my $serve = sub ($route) {
      $transport = Sentry::Transport::Memory->new;
      Sentry::SDK->init({
        transport          => $transport,
        traces_sample_rate => 1,
        ignore_spans       => ['/internal/', { name => qr/:token\z/ }],
      });
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = begin();
        Sentry::SDK->start_span({ name => 'before' })->end;
        $request->set_name("POST $route",
          Sentry::Internal::TransactionSource::ROUTE);
        Sentry::SDK->start_span({ name => 'after' })->end;
        $request->finish(200);
      });
      Sentry::SDK->flush;
      return [
        [map { $_->{name} } $transport->spans->@*],
        $transport->discarded_events
      ];
    };

    it 'is dropped with its spans by the names of ignore_spans' => sub {
      is_deeply [map { $serve->($_) } '/internal/:page', '/reset/:token'],
        [
          [[], [{ reason => 'ignored', category => 'span', quantity => 3 }]],
          [[], [{ reason => 'ignored', category => 'span', quantity => 3 }]],
        ];
    };

    it 'is sent by other names' => sub {
      is_deeply $serve->('/users/:id'),
        [['before', 'after', 'POST /users/:id'], []];
    };
  };

  # https://develop.sentry.dev/sdk/telemetry/spans/#span-attributes: the
  # route matched is http.route, also where the name is the application's
  describe 'with its route' => sub {
    my sub routed () {
      Sentry::SDK->flush;
      return [
        map {
          my $root = $_;
          [
            $root->{name},
            map { attribute($root, $_) }
              qw(sentry.segment.name.source http.route)
          ]
        } $transport->root_spans->@*
      ];
    }

    it 'from the start is named after it' => sub {
      Sentry::Instrumentation::Web::Request->in_scopes(
        sub ($) { begin(route => '/users/:id')->finish(200) });

      is_deeply routed(), [['POST /users/:id', 'route', '/users/:id']];
    };

    it 'set later is named after it, unless the application named it' => sub {
      for my $name (['POST /users/*', 'url'], ['Signup', 'custom']) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          begin()->set_name($name->@*)->set_route('/users/:id')->finish(200);
        });
      }

      is_deeply routed(),
        [
          ['POST /users/:id', 'route',  '/users/:id'],
          ['Signup',          'custom', '/users/:id'],
        ];
    };

    it 'is set by an adapter adopting the request' => sub {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $server = begin();
        Sentry::Instrumentation::Web::Request->begin(route => '/users/:id');
        $server->finish(200);
      });

      is_deeply routed(), [['POST /users/:id', 'route', '/users/:id']];
    };

    # Whenever the route is known, whatever the request is called
    it 'drops the request by the http.route of ignore_spans' => sub {
      Sentry::SDK->init({
        transport          => $transport,
        traces_sample_rate => 1,
        ignore_spans => [{ attributes => { 'http.route' => '/users/:id' } }],
      });
      Sentry::Instrumentation::Web::Request->in_scopes($_)
        for sub ($) { begin(route => '/users/:id')->finish(200) },
        sub ($) { begin()->set_route('/users/:id')->finish(200) }, sub ($) {
          begin()
          ->set_name('Signup', Sentry::Internal::TransactionSource::CUSTOM)
          ->set_route('/users/:id')
          ->finish(200);
        };
      Sentry::SDK->flush;

      is_deeply [$transport->root_spans, $transport->discarded_events],
        [[], [{ reason => 'ignored', category => 'span', quantity => 3 }]];
    };
  };

  it 'sends the logs of the request when it ends, not later' => sub {
    my $sent_before_finish;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      Sentry::SDK->logger->info('in the request');
      $sent_before_finish = scalar $transport->envelopes->@*;
      $request->finish(200);
    });

    is_deeply [
      $sent_before_finish,
      [map { [map { $_->type } $_->items->@*] } $transport->envelopes->@*]
      ],
      [0, [['log'], ['span']]];
  };

  # Spec: telemetry/logs/#buffering
  it 'leaves the logs to their batch where the server sends what is due' =>
    sub {
      Sentry::Internal::Client::Scheduler->register_loop(
        'Local::Loop' => sub { !!1 });
      for (1 .. 2) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request = begin();
          Sentry::SDK->logger->info('in the request');
          $request->finish(200);
        });
      }
      Sentry::Internal::Client::Scheduler->register_loop('Local::Loop');
      my @before_flush
      = map { [map { $_->type } $_->items->@*] } $transport->envelopes->@*;
      Sentry::SDK->flush;

      is_deeply [\@before_flush, [map { $_->{body} } $transport->logs->@*]],
      [[['span'], ['span']], ['in the request', 'in the request']];
    };

  it 'gives errors the request data and its name' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      Sentry::SDK->capture_message('oops');
      $request->finish(200);
    });

    is_deeply [sent->[0]{request}, sent->[0]{transaction}],
      [$full_request, 'POST /users/*'];
  };

  it 'leaves ids and tokens out of names made from the path' => sub {
    my @paths = qw(
      /users/42/posts /files/550e8400-e29b-41d4-a716-446655440000
      /commits/0a1b2c3d4e /reset/k3Jd9sLq0vXa7TbPz2Wy /static/app.js /v2/items
      /img/0a1b2c3d4e5f.png /confirm/aGVsbG8gd29ybGQgMTIzNDU2Nzg5MA==
      /news/release-notes-for-2024 /reset/Xq-ab-k3Jd9mZr2wQe7Lp5Vn8
      /reset/a1b2c3d4e5f6g7h8i9.abcd /reset/a1b2c3d4e5f6g7h8i9j0.Pass
    );
    for my $path (@paths) {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        begin(name => "GET $path")->finish(200);
      });
    }
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      begin()
        ->set_name('/users/:id/42', Sentry::Internal::TransactionSource::ROUTE)
        ->finish(200);
    });

    is_deeply [map { $_->{name} } summaries->@*],
      [
        'GET /users/*/posts',
        'GET /files/*',
        'GET /commits/*',
        'GET /reset/*',
        'GET /static/app.js',
        'GET /v2/items',
        'GET /img/*.png',
        'GET /confirm/*',
        'GET /news/release-notes-for-2024',
        'GET /reset/*',
        'GET /reset/*',
        'GET /reset/*',
        '/users/:id/42',
      ];
  };

  it 'gives its root span only what describes the request' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(
      sub ($) { begin()->finish(200) });

    is_deeply request_attributes(),
      {
        'url.full'                       => 'https://example.com/users/1',
        'url.path'                       => '/users/1',
        'url.scheme'                     => 'https',
        'url.query'                      => 'page=2&token=[Filtered]',
        'http.request.method'            => 'POST',
        'http.request.header.host'       => ['example.com'],
        'http.request.header.user-agent' => ['test'],
      };
  };

  it 'gives all its spans the user agent' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      Sentry::SDK->start_span({ name => 'step' })->end;
      $request->finish(200);
    });
    Sentry::SDK->flush;

    is_deeply [map { attribute($_, 'user_agent.original') }
        $transport->spans->@*], ['test', 'test'];
  };

  it 'names errors of a request whose span is not recorded' => sub {
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 0 });
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      $request->set_name('POST /users/:id',
        Sentry::Internal::TransactionSource::ROUTE);
      Sentry::SDK->capture_message('oops');
      $request->finish(200);
    });

    is_deeply [map { $_->{transaction} } sent->@*], ['POST /users/:id'];
  };

  it 'leaves the request data to the application if it sets it' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      $request->span->request({ url => 'https://example.com/' });
      Sentry::SDK->capture_message('oops');
      $request->finish(200);
    });

    is_deeply sent->[0]{request}, { url => 'https://example.com/' };
  };

  it 'tags events with the id of the request' => sub {
    stub('Local::RequestData', 'headers',
      sub ($self) { { 'X-Request-ID' => 'abc-123' } });
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      Sentry::SDK->capture_message('oops');
      $request->finish(200);
    });

    # The root span has it as header: its attributes are those of Sentry's
    # conventions, tags are none
    is_deeply [
      (map { $_->{tags}{request_id} } sent->@*),
      map { attribute($_, 'http.request.header.x-request-id') }
        summaries() && $transport->root_spans->@*
      ],
      ['abc-123', ['abc-123']];
  };

  # Hash order differs between hashes: it must not pick the id
  it 'takes the first id of names differing in case only' => sub {
    stub(
      'Local::RequestData',
      'headers',
      sub ($self) {
        my %headers = ('X-Request-ID' => 'first', 'x-request-id' => 'second');
        return { map { ($_ => $headers{$_}) } reverse sort keys %headers };
      }
    );
    for (1 .. 20) {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = begin();
        Sentry::SDK->capture_message('oops');
        $request->finish(200);
      });
    }

    is_deeply [
      sort keys { map { ($_->{tags}{request_id} => 1) } sent->@* }->%*
    ], ['first'];
  };

  it 'starts a trace of its own without the breadcrumbs of the process' =>
    sub {
      Sentry::SDK->add_breadcrumb({ message => 'process' });
      my $process_trace
      = Sentry::SDK->get_isolation_scope->propagation_context->trace_id;

      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = begin();
        Sentry::SDK->capture_message('oops');
        $request->finish(200);
      });

      is_deeply [
        sent->[0]{breadcrumbs},
        sent->[0]{contexts}{trace}{trace_id} ne $process_trace
      ],
      [undef, 1];
    };

  it 'is the current request until it is finished' => sub {
    my @current;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      push @current,
        Sentry::Instrumentation::Web::Request->current == $request->request;
      $request->finish;
      push @current, Sentry::Instrumentation::Web::Request->current;
    });

    is_deeply [@current, Sentry::Instrumentation::Web::Request->current],
      [1, undef, undef];
  };

  it 'fails with status error whatever the HTTP status' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(
      sub ($) { begin()->fail->finish(200) });

    is summaries->[0]{status}, 'error';
  };

  it 'holds sending until it is released' => sub {
    my @held;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin();
      push @held, Sentry::Internal::Transport::Queue->is_held;
      $request->finish(200)->release;
      push @held, Sentry::Internal::Transport::Queue->is_held;
    });

    is_deeply \@held, [!!1, !!0];
  };

  it 'stops holding sending back when its adapter abandons it' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(
      sub ($) { begin(); return });

    ok !Sentry::Internal::Transport::Queue->is_held;
  };

  it 'can leave sending alone' => sub {
    my $held;
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $request = begin(hold => 0);
      $held = Sentry::Internal::Transport::Queue->is_held;
      $request->finish(200);
    });

    ok !$held;
  };

  # Spec: telemetry/logs/#default-attributes, as Relay's localhost filter
  it 'is from localhost by the client address, URL or host' => sub {
    my @cases = (
      [!!1, env     => { REMOTE_ADDR       => '127.0.0.1' }],
      [!!1, env     => { REMOTE_ADDR       => '::1' }],
      [!!1, headers => { 'X-Forwarded-For' => '127.0.0.1, 192.0.2.1' }],
      [!!1, headers => { 'X-Real-IP'       => '::1' }],
      [!!1, url     => 'http://localhost:3000/'],
      [!!1, url     => 'http://app.localhost/'],
      [!!1, url     => 'http://127.0.0.1/'],
      [!!1, headers => { Host => 'localhost:8080' }],
      [!!1, headers => { 'X-Forwarded-Host' => '127.0.0.1' }], [!!0],
      [!!0, env     => { REMOTE_ADDR => '192.0.2.1' }],
      [!!0, url     => 'http://localhost.example.com/'],
      [!!0, headers => { Host => 'app.localhost' }],
      [!!0, headers => { Host => '[::1]:8080' }],
      # A proxy on the same host connects from there, to there: the client
      # and the host it asked for are in its headers
      [
        !!0,
        env     => { REMOTE_ADDR       => '127.0.0.1' },
        headers => { 'X-Forwarded-For' => '192.0.2.1' }
      ],
      [
        !!0,
        url     => 'http://127.0.0.1:8080/',
        headers => {
          Host               => '127.0.0.1:8080',
          'X-Forwarded-For'  => '203.0.113.5',
          'X-Forwarded-Host' => 'www.example.com',
        }
      ],
      [
        !!0,
        headers =>
          { Host => 'localhost', 'X-Forwarded-Host' => 'www.example.com' }
      ],
    );
    my $local = sub (%data) {
      Sentry::Instrumentation::Web::Request->new(
        data => Local::GivenData->new(%data))->is_localhost;
    };

    is_deeply [map { [$_->[0], @$_[1 .. $#$_]] } @cases],
      [map { [$local->(@$_[1 .. $#$_]), @$_[1 .. $#$_]] } @cases];
  };

  # Spec: telemetry/traces/#traceoptionsrequests
  describe 'of method OPTIONS' => sub {
    my $serve = sub () {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = begin(
          data => Local::GivenData->new(method => 'OPTIONS'),
          name => 'OPTIONS /',
        );
        Sentry::SDK->start_span({ name => 'step' })->end;
        $request->finish(204);
      });
      Sentry::SDK->flush;
      return [
        [map { $_->{name} } $transport->spans->@*],
        $transport->discarded_events
      ];
    };

    it 'is not traced' => sub {
      is_deeply $serve->(), [[], []];
    };

    # Spec: foundations/trace-propagation/#spec-default-propagation
    it 'passes on the negative decision of traces_sample_rate 0' => sub {
      Sentry::SDK->init({ transport => $transport, traces_sample_rate => 0 });
      my ($propagated, $trace)
        = Sentry::Instrumentation::Web::Request->in_scopes(sub ($scope) {
          my $request = begin(
            data => Local::GivenData->new(method => 'OPTIONS'),
            name => 'OPTIONS /',
          );
          my @propagated = Sentry::Scope->trace_propagation;
          $request->finish(204);
          return ([@propagated], $scope->propagation_context);
        });

      is_deeply $propagated,
        [
          join('-', $trace->trace_id, $trace->span_id, 0),
          {
            trace_id    => "@{[ $trace->trace_id ]}",
            environment => 'production',
            sample_rand => sprintf('%.6f', $trace->sample_rand),
            sample_rate => '0',
            sampled     => 'false',
          }
        ];
    };

    it 'is traced with trace_options_requests' => sub {
      Sentry::SDK->init({
        transport              => $transport,
        traces_sample_rate     => 1,
        trace_options_requests => 1,
      });

      is_deeply $serve->(), [['step', 'OPTIONS /'], []];
    };
  };

  # Named like Sentry's inbound filter for health checks drops: when it
  # starts, or once renamed to its route
  describe 'of a health check' => sub {
    my $serve = sub ($name, $route = undef) {
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $request = begin(name => $name);
        Sentry::SDK->start_span({ name => 'step' })->end;
        $request->set_route($route) if defined $route;
        $request->finish(200);
      });
      Sentry::SDK->flush;
      return [
        [map { $_->{name} } $transport->spans->@*],
        $transport->discarded_events
      ];
    };

    it 'is not recorded, counted as ignored' => sub {
      is_deeply [$serve->('POST /healthz'), $serve->('POST /app', '/ping')],
        [
          [[], [{ reason => 'ignored', category => 'span', quantity => 2 }]],
          [[], [{ reason => 'ignored', category => 'span', quantity => 4 }]],
        ];
    };

    # By the path it starts with, as a route may come too late for the
    # requests it makes. Sentry's filter would keep GET /users/:name.
    it 'is told by its path at its start, also if a route follows' => sub {
      is_deeply $serve->('POST /users/up', '/users/:name'),
        [[], [{ reason => 'ignored', category => 'span', quantity => 2 }]];
    };

    # Spec: foundations/trace-propagation/#spec-default-propagation
    it 'passes on a negative decision, whatever its name source' => sub {
      my %propagated;
      for my $start (
        [name  => 'GET /health', source => 'url'],
        [route => '/health'],
        [name  => 'GET /health', source => 'custom']
      ) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($scope) {
          my $request = begin(@$start);
          my ($traceparent) = Sentry::Scope->trace_propagation;
          $propagated{"@$start"}
            = [$traceparent =~ /-([01])\z/, $request->span->is_recording];
          $request->finish(200);
        });
      }
      Sentry::SDK->flush;

      is_deeply [\%propagated, $transport->discarded_events],
        [
          {
            map { ($_ => ['0', !!0]) } 'name GET /health source url',
            'route /health',
            'name GET /health source custom'
          },
          [{ reason => 'ignored', category => 'span', quantity => 3 }]
        ];
    };

    it 'sends its errors with its trace' => sub {
      my $trace;
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($scope) {
        my $request = begin(name => 'GET /health');
        Sentry::SDK->capture_message('unhealthy');
        $trace = $scope->propagation_context;
        $request->finish(503);
      });
      Sentry::SDK->flush;
      my ($event) = sent->@*;

      is_deeply [
        $event->{message} // $event->{logentry}{formatted},
        $event->{contexts}{trace}{trace_id}
        ],
        ['unhealthy', "@{[ $trace->trace_id ]}"];
    };

    it 'is traced with trace_health_checks' => sub {
      Sentry::SDK->init({
        transport           => $transport,
        traces_sample_rate  => 1,
        trace_health_checks => 1,
      });

      is_deeply $serve->('POST /healthz'), [['step', 'POST /healthz'], []];
    };
  };

  # Spec: telemetry/traces/#traceignorestatuscodes
  describe 'answered with a status of trace_ignore_status_codes' => sub {
    my $serve = sub (@statuses) {
      for my $status (@statuses) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request = begin(name => 'GET /');
          Sentry::SDK->start_span({ name => 'step' })->end;
          $request->finish($status);
        });
      }
      return [
        [
          map { attribute($_, 'http.response.status_code') }
            summaries() && $transport->root_spans->@*
        ],
        $transport->discarded_events
      ];
    };

    before each => sub {
      Sentry::SDK->init({
        transport                 => $transport,
        traces_sample_rate        => 1,
        trace_ignore_status_codes => [404, [500, 502]],
      });
    };

    it 'is not sampled, with its spans' => sub {
      is_deeply $serve->(200, 403, 404, 499, 500, 501, 502, 503),
        [
          [200, 403, 499, 503],
          [{ reason => 'event_processor', category => 'span', quantity => 8 }]
        ];
    };

    it 'tells why in the debug log' => sub {
      Sentry::SDK->init({
        transport                 => $transport,
        traces_sample_rate        => 1,
        trace_ignore_status_codes => [404],
        debug                     => 1,
      });
      my $stderr = stderr_of { $serve->(404) };

      like $stderr,
        qr/Not sending 'GET \/': its HTTP status 404 is in trace_ignore_status_codes/;
    };
  };

  describe 'nested in another request' => sub {
    my (%state, @scopes);

    before each => sub {
      %state  = ();
      @scopes = ();
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($outer_scope) {
        my $outer = begin();
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($inner_scope) {
          push @scopes, $inner_scope == $outer_scope;
          my $inner = begin(
            name   => 'GET show',
            source => Sentry::Internal::TransactionSource::COMPONENT
          );
          $inner->fail->finish(200)->release;
          %state = (
            held_after_inner    => Sentry::Internal::Transport::Queue->is_held,
            request_after_inner =>
              !!Sentry::Instrumentation::Web::Request->current,
          );
        });
        $state{sent_after_inner} = scalar $transport->envelopes->@*;
        $outer->finish(200)->release;
        $state{held_after_outer}
          = Sentry::Internal::Transport::Queue->is_held;
      });
    };

    it 'runs in the scopes of the outer request' => sub {
      is_deeply \@scopes, [1];
    };

    # Its callbacks may need the framework's objects, gone when the outer
    # request ends
    it 'ends the span, leaving the request and sending to the outer' => sub {
      is_deeply \%state,
        {
          held_after_inner    => !!1,
          request_after_inner => !!1,
          sent_after_inner    => 1,
          held_after_outer    => !!0,
        };
    };

    it 'renames and fails the outer span' => sub {
      is_deeply summaries,
        [{
          name   => 'GET show',
          source => 'component',
          status => 'error',
          op     => 'http.server',
        }];
    };
  };

  it 'names the framework adopting the request as origin' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $outer = begin(origin => 'auto.http.fcgi');
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        begin(origin => 'auto.http.cgi_application')->finish(200);
      });
      $outer->finish(200);
    });

    is_deeply [map { attribute($_, 'sentry.origin') }
        summaries() && $transport->root_spans->@*],
      ['auto.http.cgi_application'];
  };

  it 'leaves the request data to the framework adopting the request' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $outer = begin();
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        begin(data => Local::FrameworkData->new)->finish(200);
      });
      $outer->finish(200);
    });

    is_deeply request_attributes(),
      {
        'url.full'            => 'http://localhost/',
        'url.path'            => '/',
        'url.scheme'          => 'http',
        'http.request.method' => 'GET',
      };
  };

  it 'describes adopted requests as a server outliving them saw them' => sub {
    Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
      my $outer = begin(data => Local::ServerData->new);
      Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
        my $inner = begin(data => Local::FrameworkData->new);
        Sentry::SDK->capture_message('oops');
        $inner->finish(200);
      });
      $outer->finish(200);
    });

    is_deeply [(map { $_->{request} } sent->@*), request_attributes()],
      [
        $full_request,
        {
          'url.full'                       => 'https://example.com/users/1',
          'url.path'                       => '/users/1',
          'url.scheme'                     => 'https',
          'url.query'                      => 'page=2&token=[Filtered]',
          'http.request.method'            => 'POST',
          'http.request.header.host'       => ['example.com'],
          'http.request.header.user-agent' => ['test'],
        }
      ];
  };
};

runtests;
