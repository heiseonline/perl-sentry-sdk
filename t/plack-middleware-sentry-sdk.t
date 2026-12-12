use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
use Local::Spec;

BEGIN {
  eval { require Plack::Middleware::SentrySDK; 1 }
    or Test::More::plan(skip_all => 'Plack is not installed');
}

use CGI                      ();
use Fixture::PlackMiddleware qw(inner_failure);
use Mock::Sentry::Delivery;
use Sentry::Internal::Client::Cores ();
use Sentry::DSN;
use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::Integration::CGIApplication;
use Sentry::SDK;
use Sentry::Test::Clock;
use Sentry::Transport::Http;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;
use Scalar::Util              qw(weaken);
use Sentry::Internal::Process ();

my $transport;
my @held;    # whether sending was held at points of interest

# The events and spans sent, in this order; spans (type span, root spans
# type root) with their attributes as plain values
sub sent () {
  Sentry::Internal::Client::Cores->current->send_buffered('span');
  return [
    map {
          $_->type eq 'event' ? $_->payload
        : $_->type eq 'span'  ? map { _span($_) }
        $_->payload->{items}->@*
        : ()
    } map { $_->items->@* } $transport->envelopes->@*
  ];
}

sub _span ($span) {
  my $attributes = $span->{attributes};
  return {
    $span->%*,
    type       => $span->{is_segment} ? 'root' : 'span',
    attributes =>
      { map { ($_ => $attributes->{$_}{value}) } keys $attributes->%* },
  };
}

# The events and root spans sent
sub sent_roots () {
  return [grep { ($_->{type} // 'event') ne 'span' } sent()->@*];
}

sub _is_root ($sent) { return ($sent->{type} // '') eq 'root' }

sub summaries () {
  return [
    map {
      my $root = _is_root($_);
      +{
        type   => $_->{type} // 'event',
        name   => $root ? $_->{name} : $_->{transaction},
        source => $root
        ? $_->{attributes}{'sentry.segment.name.source'}
        : undef,
        status    => $root ? $_->{status} : undef,
        message   => $_->{message} // thrown_exception($_)->{value},
        mechanism => thrown_exception($_)->{mechanism}{type},
        user      => $root ? $_->{attributes}{'user.id'} : $_->{user},
      }
    } sent_roots()->@*
  ];
}

{

  package My::Error;
  use Sentry::Internal::Base -base;
  has [qw(message cause)];

  package My::App;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('dies');
    $self->run_modes([qw(dies)]);
  }

  sub dies ($self) { die "run mode died\n" }

  package My::Routed;
  use Sentry::Internal::Base 'CGI::Application';

  sub setup ($self) {
    $self->start_mode('show');
    $self->run_modes([qw(show)]);
  }

  sub show ($self) {
    Sentry::SDK->capture_message('shown');
    return 'shown';
  }
}

our $app = Plack::Middleware::SentrySDK->wrap(sub ($env) {
  my $path = $env->{PATH_INFO};
  push @held, Sentry::Internal::Transport::Queue->is_held;
  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_transaction_name('GET My::Page');
  }) if $path =~ m{\A/renamed};
  die "app died\n" if $path eq '/dies' || $path eq '/renamed-dies';
  if ($path eq '/captured-dies') {
    eval { die "captured\n" };
    Sentry::SDK->capture_exception($@);
    die $@;
  }
  if ($path eq '/routed') {
    local $ENV{CGI_APP_RETURN_ONLY} = 1;
    My::Routed->new(QUERY => CGI->new({}))->run;
  }
  if ($path eq '/cgiapp' || $path eq '/renamed-cgiapp') {
    local $ENV{CGI_APP_RETURN_ONLY} = 1;
    My::App->new(QUERY => CGI->new({}))->run;
  }
  Sentry::SDK->set_user({ id => $1 }) if $env->{QUERY_STRING} =~ /user=(\w+)/;
  Sentry::SDK->capture_message('hello')
    if $path eq '/capture' || $path eq '/renamed';
  return sub ($responder) {
    my $writer = $responder->([200, ['Content-Type' => 'text/plain']]);
    $writer->write('streamed');
    push @held, Sentry::Internal::Transport::Queue->is_held;
    $writer->close;
    }
    if $path eq '/stream';
  return [404, ['Content-Type' => 'text/plain'], ['nope']]
    if $path eq '/missing';
  return [200, ['Content-Type' => 'text/plain'], ['hello']];
});

sub chained_failure ($env) {
  eval { inner_failure(); 1 } and return [200, [], []];
  my $cause = $@;
  die My::Error->new(message => 'outer', cause => $cause);
}

sub env (%args) {
  my ($path, $query) = split /\?/, $args{uri} // '/', 2;
  return {
    REQUEST_METHOD    => 'GET',
    REQUEST_URI       => $args{uri} // '/',
    PATH_INFO         => $path,
    QUERY_STRING      => $query // '',
    SERVER_NAME       => 'example.com',
    SERVER_PORT       => 80,
    HTTP_HOST         => 'example.com',
    'psgi.url_scheme' => 'http',
    $args{cleanup}
    ? ('psgix.cleanup' => 1, 'psgix.cleanup.handlers' => [])
    : (), ($args{env} // {})->%*,
  };
}

# Serves the request like a server: writes the body, then closes it, then
# runs the cleanup handlers
sub serve (%args) {
  my $env = env(%args);
  my $res = $app->($env);
  my @body;
  my $write = sub ($res) {
    if (@$res > 2) {
      my $body = $res->[2];
      if (ref $body eq 'ARRAY') { push @body, @$body }
      else {
        while (defined(my $line = $body->getline)) { push @body, $line }
        push @held, Sentry::Internal::Transport::Queue->is_held;
        $body->close;
      }
      return;
    }
    return Plack::Util::inline_object(
      write => sub ($chunk) { push @body, $chunk },
      close => sub { },
    );
  };
  ref $res eq 'CODE' ? $res->($write) : $write->($res);
  push @held, Sentry::Internal::Transport::Queue->is_held;
  $_->($env) for ($env->{'psgix.cleanup.handlers'} // [])->@*;
  push @held, Sentry::Internal::Transport::Queue->is_held;
  return join '', @body;
}

# The client of the request of an error
sub client_of_error () {
  serve(
    uri => '/capture',
    env =>
      { REMOTE_ADDR => '203.0.113.7', HTTP_X_FORWARDED_FOR => '198.51.100.1', }
  );
  my $request = sent()->[0]{request};
  return {
    env       => $request->{env},
    forwarded => $request->{headers}{'X-Forwarded-For'},
  };
}

describe 'Plack::Middleware::SentrySDK' => sub {
  before each => sub {
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({ transport => $transport, traces_sample_rate => 1 });
    @held = ();
  };

  after each => sub {
    Sentry::Internal::Process->reset_for_tests;
  };

  # Requests are the release health of a server, not its processes
  it 'counts the requests as sessions' => sub {
    my $clock = Sentry::Test::Clock->freeze(1_767_225_630);
    Sentry::SDK->init({ transport => $transport, release => 'app@1.0' });
    serve(uri => '/');
    serve(uri => '/capture');
    eval { serve(uri => '/dies') };
    Sentry::SDK->close;

    is_deeply [map { [$_->type, decode_json(encode_json($_->payload))]; }
      grep { $_->type =~ /\Asessions?\z/ }
      map  { $_->items->@* } $transport->envelopes->@*],
      [[
        sessions => {
          attrs      => { release => 'app@1.0', environment => 'production' },
          aggregates => [{
            started   => '2026-01-01T00:00:00.000Z',
            exited    => 2,
            unhandled => 1
          }],
        }
      ]];
  };

  it 'gives traces_sampler the request' => sub {
    my @requests;
    Sentry::SDK->init({
      transport      => $transport,
      traces_sampler => sub ($context) {
        push @requests,
          { map { ($_ => $context->{$_}) }
            grep {/\A(?:url|http\.request)\./} keys $context->%* };
        return 0;
      },
    });
    serve(uri => '/missing?page=2', env => { HTTP_X_PROBE => 'health' });

    is_deeply \@requests,
      [{
        'url.full'                    => 'http://example.com/missing',
        'url.path'                    => '/missing',
        'url.scheme'                  => 'http',
        'url.query'                   => 'page=2',
        'http.request.method'         => 'GET',
        'http.request.header.host'    => ['example.com'],
        'http.request.header.x-probe' => ['health'],
      }];
  };

  it 'gives every request a root span and its scopes' => sub {
    serve(uri => '/capture?user=jane');
    serve(uri => '/missing');

    is_deeply summaries,
      [
        {
          type      => 'event',
          name      => 'GET /capture',
          source    => undef,
          status    => undef,
          message   => 'hello',
          mechanism => undef,
          user      => { id => 'jane' },
        },
        {
          type      => 'root',
          name      => 'GET /capture',
          source    => 'url',
          status    => 'ok',
          message   => undef,
          mechanism => undef,
          user      => 'jane',
        },
        {
          type      => 'root',
          name      => 'GET /missing',
          source    => 'url',
          status    => 'error',
          message   => undef,
          mechanism => undef,
          user      => undef,
        },
      ];
  };

  it 'marks the root span as made by the middleware' => sub {
    serve(uri => '/missing');

    is_deeply [map { $_->{attributes}{'sentry.origin'} } sent()->@*],
      ['auto.http.plack'];
  };

  it 'gives the root span and errors the name the application gave' => sub {
    serve(uri => '/renamed');
    eval { serve(uri => '/renamed-dies'); 1 } and fail 'serve must die';

    is_deeply [map { [$_->@{qw(type name source message)}] } summaries->@*],
      [
        ['event', 'GET My::Page', undef,    'hello'],
        ['root',  'GET My::Page', 'custom', undef],
        ['event', 'GET My::Page', undef,    'app died'],
        ['root',  'GET My::Page', 'custom', undef],
      ];
  };

  # Root spans get only the headers that describe the request
  it 'names the headers as HTTP does' => sub {
    serve(
      uri => '/capture',
      env => {
        HTTP_USER_AGENT        => 'test',
        HTTP_X_FORWARDED_PROTO => 'https',
        CONTENT_TYPE           => 'text/plain',
        CONTENT_LENGTH         => 0,
      }
    );

    my %described = (
      Host             => 'example.com',
      'User-Agent'     => 'test',
      'Content-Type'   => 'text/plain',
      'Content-Length' => 0,
    );
    my ($event, $root) = sent()->@*;
    is_deeply [
      $event->{request}{headers},
      {
        map {
          /\Ahttp\.request\.header\.(.+)/
            ? ($1 => $root->{attributes}{$_})
            : ()
        } keys $root->{attributes}->%*
      }
      ],
      [
        { %described, 'X-Forwarded-Proto' => 'https' },
        {
          host             => ['example.com'],
          'user-agent'     => ['test'],
          'content-type'   => ['text/plain'],
          'content-length' => ['0'],
        }
      ];
  };

  it 'captures exceptions and rethrows them' => sub {
    my $error = eval { serve(uri => '/dies'); '' } // $@;

    is_deeply [
      $error,
      map { [$_->@{qw(type message mechanism status)}] } summaries->@*
      ],
      [
        "app died\n",
        ['event', 'app died', 'auto.http.plack', undef],
        ['root',  undef,      undef,             'error'],
      ];
  };

  it 'does not capture again what the application captured' => sub {
    eval { serve(uri => '/captured-dies') };

    is_deeply [map { [$_->@{qw(type message mechanism status)}] }
        summaries->@*],
      [
        ['event', 'captured', 'generic', undef],
        ['root',  undef,      undef,     'error'],
      ];
  };

  it 'leaves $@ to the application and its caller as without it' => sub {
    my $seen;
    my $plain = sub ($env) {
      $seen = $@;
      eval { die "own\n" };
      return [200, ['Content-Type' => 'text/plain'], ['hello']];
    };
    my $errsv = sub ($app) {
      local $@ = "earlier\n";
      $app->(env());
      return [$seen, $@];
    };
    my $without_sdk = $errsv->($plain);

    is_deeply $errsv->(Plack::Middleware::SentrySDK->wrap($plain)),
      $without_sdk;
  };

  it 'leaves exceptions to frameworks instrumented on their own' => sub {
    eval { serve(uri => '/cgiapp') };

    is_deeply [
      map { [
        $_->{type} // 'event',
        thrown_exception($_)->{mechanism}{type},
        _is_root($_)
        ? ($_->{status}, $_->{attributes}{'http.response.status_code'})
        : (undef, undef),
      ] } sent()->@*
      ],
      [
        ['event', 'auto.http.cgi_application', undef,   undef],
        ['root',  undef,                       'error', 500],
      ];
  };

  it 'drops a request whose route ignore_spans names, not its errors' => sub {
    Sentry::SDK->init({
      transport          => $transport,
      traces_sample_rate => 1,
      ignore_spans       => ['/internal/'],
      integrations       => [
        Sentry::Integration::CGIApplication->new(
          route => sub ($app) {'/internal/:page'}
        )
      ],
    });
    serve(uri => '/routed');

    is_deeply [
      [map { [$_->@{qw(type name)}] } summaries->@*],
      $transport->discarded_events
      ],
      [
        [['event', 'GET /internal/:page']],
        [{ reason => 'ignored', category => 'span', quantity => 1 }]
      ];
  };

  it 'keeps the name the application gave before a framework took over' =>
    sub {
      eval { serve(uri => '/renamed-cgiapp') };

      is_deeply [map { [$_->@{qw(type name source)}] } summaries->@*],
      [['event', 'GET My::Page', undef], ['root', 'GET My::Page', 'custom'],];
    };

  describe 'personal data' => sub {

    it 'is sent with SENTRY_SEND_DEFAULT_PII' => sub {
      local $ENV{SENTRY_SEND_DEFAULT_PII} = 'on';
      Sentry::SDK->init({ transport => $transport });

      is_deeply client_of_error(),
        {
          env => {
            REMOTE_ADDR => '203.0.113.7',
            SERVER_NAME => 'example.com',
            SERVER_PORT => 80,
          },
          forwarded => '198.51.100.1',
        };
    };

    it 'is not sent otherwise' => sub {
      local $ENV{SENTRY_SEND_DEFAULT_PII} = 'off';
      Sentry::SDK->init({ transport => $transport });

      is_deeply client_of_error(),
        {
          env       => { SERVER_NAME => 'example.com', SERVER_PORT => 80 },
          forwarded => '[Filtered]',
        };
    };
  };

  # E.g. by the application and again by the configuration of the server
  it 'records a request once when mounted twice' => sub {
    local $app = Plack::Middleware::SentrySDK->wrap($app);
    my @cleanup;
    my @responses = map {
      serve(
        uri => $_,
        env => { 'psgix.cleanup' => 1, 'psgix.cleanup.handlers' => \@cleanup }
      )
    } qw(/capture /missing);
    eval { serve(uri => '/dies') };

    is_deeply [
      \@responses,
      scalar @cleanup,
      map { [$_->@{qw(type name message mechanism status)}] } summaries->@*
      ],
      [
        ['hello', 'nope'],
        2,
        ['event', 'GET /capture', 'hello',    undef,             undef],
        ['root',  'GET /capture', undef,      undef,             'ok'],
        ['root',  'GET /missing', undef,      undef,             'error'],
        ['event', 'GET /dies',    'app died', 'auto.http.plack', undef],
        ['root',  'GET /dies',    undef,      undef,             'error'],
      ];
  };

  it 'names requests of methods it does not know _OTHER' => sub {
    serve(uri => '/missing', env => { REQUEST_METHOD => $_ })
      for qw(FOO post);

    is_deeply [map { $_->{name} } summaries->@*],
      ['_OTHER /missing', 'POST /missing'];
  };

  it 'sends in the cleanup phase of servers that have one' => sub {
    serve(uri => '/', cleanup => 1);

    # in the app, after the body was written, after cleanup
    is_deeply \@held, [!!1, !!1, !!0];
  };

  it 'frees the environment of a served request' => sub {
    my $env = env(uri => '/', cleanup => 1);
    $app->($env);
    $_->($env) for $env->{'psgix.cleanup.handlers'}->@*;
    weaken(my $freed = $env);
    undef $env;

    is $freed, undef;
  };

  it 'sends once the server closed the body otherwise' => sub {
    serve(uri => '/');

    # in the app, before closing the body, after
    is_deeply \@held, [!!1, !!1, !!0, !!0];
  };

  it 'adds Content-Length where the server would answer chunked' => sub {
    my $headers_of = sub ($method, $res, %args) {
      my $wrapped = Plack::Middleware::SentrySDK->wrap(sub ($) {$res});
      return $wrapped->(env(env => { REQUEST_METHOD => $method }, %args))
        ->[1];
    };
    open my $file, '<', __FILE__ or die $!;

    is_deeply [
      $headers_of->(GET  => [200, [],                      ['he', 'llo']]),
      $headers_of->(GET  => [200, [],                      $file]),
      $headers_of->(POST => [404, ['X-A' => 1],            []]),
      $headers_of->(HEAD => [200, [],                      []]),
      $headers_of->(GET  => [204, [],                      []]),
      $headers_of->(GET  => [304, [],                      []]),
      $headers_of->(GET  => [200, ['Content-Length' => 9], ['hello']]),
      $headers_of->(GET  => [200, ['Transfer-Encoding' => 'gzip'], ['x']]),
      $headers_of->(GET  => [200, [], ['hello']], cleanup => 1),
      ],
      [
        ['Content-Length' => 5],
        ['Content-Length' => -s __FILE__],
        ['X-A'            => 1, 'Content-Length' => 0],
        [],
        [],
        [],
        ['Content-Length'    => 9],
        ['Transfer-Encoding' => 'gzip'],
        [],
      ];
  };

  it 'sends once a streaming application closed its writer' => sub {
    is_deeply [serve(uri => '/stream'), \@held],
      ['streamed', [!!1, !!1, !!0, !!0]];
  };

  # Servers of event loops (Twiggy, Feersum) call it once the request is
  # read, after the middleware returned
  it 'runs a delayed response in the scopes of its request' => sub {
    local $app = Plack::Middleware::SentrySDK->wrap(sub ($env) {
      Sentry::SDK->set_tag(request => $env->{PATH_INFO});
      Sentry::SDK->set_attributes({ request => $env->{PATH_INFO} });
      return sub ($responder) {
        Sentry::SDK->start_span(
          { name => 'wait', attributes => { 'sentry.op' => 'function' } })
          ->end;
        Sentry::SDK->set_tag(answered => 1);
        Sentry::SDK->set_attributes({ answered => 1 });
        Sentry::SDK->capture_message('waited');
        $responder->([200, [], ['ok']]);
      };
    });
    serve(uri => '/delayed');

    my ($event, $span, $root) = sent()->@*;
    is_deeply [
      [$event->{transaction}, $event->{tags}],
      [
        $root->{name},
        $root->{attributes}->@{qw(request answered http.response.status_code)}
      ],
      [$span->@{qw(type name trace_id parent_span_id)}],
      ],
      [
        ['GET /delayed', { request => '/delayed', answered => 1 }],
        ['GET /delayed', '/delayed', 1,                 200],
        ['span',         'wait',     $root->{trace_id}, $root->{span_id}],
      ];
  };

  # plackup enables it in development; its die handler replaces the SDK's
  it
    'reports where strings were thrown under Plack::Middleware::StackTrace' =>
    sub {
      require Plack::Middleware::StackTrace;
      my $traced
      = Plack::Middleware::StackTrace->wrap(
        Plack::Middleware::SentrySDK->wrap(\&chained_failure),
        no_print_errors => 1);
      $traced->(env(uri => '/'));

      my ($event)
      = map { decode_json(encode_json($_)) }
      grep { $_->{exception} } sent()->@*;
      # The outer object has no stack of its own: the capture's is used
      my ($inner, $outer) = $event->{exception}{values}->@*;
      is_deeply [
        $inner->{value}, $inner->{stacktrace}{frames}[-1]{lineno},
        $outer->{value}, scalar $outer->{stacktrace}{frames}->@* > 0
      ],
      ['inner', 11, 'outer', 1];
    };

  describe 'when the application dies' => sub {
    my $sender;

    before each => sub {
      $sender = Mock::Sentry::Delivery->new;
      Sentry::SDK->init({
        transport => Sentry::Transport::Http->new(
          dsn      => Sentry::DSN->parse('https://key@example.com/1')->value,
          delivery => $sender,
          loop_delivery     => $sender->loop,
          background_sender => 0,
        ),
        traces_sample_rate => 1,
      });
    };

    my $sent = sub () {
      return [map { $_->{envelope}{items}[0]{header}{type} }
          $sender->requests->@*];
    };

    # A persistent server would otherwise keep them until its next request.
    # The error page waits: every request ends by the deadline.
    it 'sends before rethrowing if the server has no cleanup phase' => sub {
      eval { serve(uri => '/dies'); 1 } and fail 'the request must die';

      is_deeply [$sent->(),
        [map { defined $_->{seconds_left} } $sender->requests->@*]],
        [['event', 'span'], [!!1, !!1]];
    };

    it 'sends in the cleanup phase of servers that have one' => sub {
      my $env = env(uri => '/dies', cleanup => 1);
      eval { $app->($env); 1 } and fail 'the request must die';
      my $sent_when_dying = $sent->();
      $_->($env) for $env->{'psgix.cleanup.handlers'}->@*;

      is_deeply [$sent_when_dying, $sent->()], [[], ['event', 'span']];
    };
  };
};

runtests;
