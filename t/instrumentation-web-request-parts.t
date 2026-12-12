use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture                                  qw(stderr_of);
use Local::Scopes                                   qw(fresh_scopes);
use Sentry::Instrumentation::Web::Request::Capture  ();
use Sentry::Instrumentation::Web::Request::RootSpan ();
use Sentry::Instrumentation::Web::Request::Session  ();
use Sentry::Instrumentation::Web::RequestData::Env  ();
use Sentry::Internal::CallContext                   ();
use Sentry::Internal::TransactionSource             ();
use Sentry::Scope                                   ();
use Sentry::SDK                                     ();
use Sentry::Transport::Memory                       ();

{

  # A request whose reading fails
  package Local::BrokenData;
  use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

  sub method             ($self) { die "no method\n" }
  sub url                ($self) { die "no url\n" }
  sub normalized_headers ($self) { die "no headers\n" }
}

sub env_capture (%environment) {
  return Sentry::Instrumentation::Web::Request::Capture->new(
    data => Sentry::Instrumentation::Web::RequestData::Env->new(
      environment => { HTTP_HOST => 'example.com', %environment }
    )
  );
}

describe 'Sentry::Instrumentation::Web::Request::Capture' => sub {
  it 'reads a request it fails to read as one lacking that, logging why' =>
    sub {
      my $capture = Sentry::Instrumentation::Web::Request::Capture->new(
        data => Local::BrokenData->new);
      my @read;
      my $stderr = stderr_of {
        @read = ($capture->method, $capture->headers, $capture->is_localhost);
      };

      is_deeply [@read, [sort split /\n/, $stderr]],
      [
        '',
        {},
        !!0,
        [
            '[Sentry] ERROR: Sentry::SDK failed to read the request headers: '
          . 'no headers',
          '[Sentry] ERROR: Sentry::SDK failed to read the request: no headers',
        ]
      ];
    };

  it 'reads nothing without request data' => sub {
    my $capture = Sentry::Instrumentation::Web::Request::Capture->new;

    is_deeply [
      $capture->method,     $capture->headers,
      $capture->request_id, $capture->is_localhost
      ],
      ['', {}, undef, !!0];
  };

  it 'keeps what it judged once when a framework adopts the request' => sub {
    my $capture = env_capture(REMOTE_ADDR => '127.0.0.1');
    my $local   = $capture->is_localhost;
    my $adopted
      = $capture->adopting(Sentry::Instrumentation::Web::RequestData::Env->new(
        environment => { REMOTE_ADDR => '192.0.2.1' }
      ));

    is_deeply [$local, $adopted->is_localhost], [!!1, !!1];
  };
};

describe 'Sentry::Instrumentation::Web::Request::Session' => sub {
  my $transport;

  before each => sub {
    fresh_scopes();
    $transport = Sentry::Transport::Memory->new;
    Sentry::SDK->init({
      dsn       => 'https://key@sentry.example.com/1',
      transport => $transport,
      release   => '1.0',
    });
  };

  after each => sub { Sentry::SDK->close };

  it 'is ended once' => sub {
    my $context = Sentry::Internal::CallContext->current;
    my $session
      = Sentry::Instrumentation::Web::Request::Session->start($context,
        Sentry::Scope->get_isolation_scope);
    my $started = $session->session;
    $session->end($context)->end($context);

    is_deeply [defined $started, $started->is_ended, $session->session],
      [!!1, !!1, undef];
  };

  it 'is none without auto_session_tracking' => sub {
    Sentry::SDK->init({
      dsn                   => 'https://key@sentry.example.com/1',
      transport             => $transport,
      release               => '1.0',
      auto_session_tracking => !!0,
    });

    is(
      Sentry::Instrumentation::Web::Request::Session->start(
        Sentry::Internal::CallContext->current,
        Sentry::Scope->get_isolation_scope
      ),
      undef
    );
  };

  it 'is none without release' => sub {
    Sentry::SDK->init({
      dsn => 'https://key@sentry.example.com/1', transport => $transport, });

    is(
      Sentry::Instrumentation::Web::Request::Session->start(
        Sentry::Internal::CallContext->current,
        Sentry::Scope->get_isolation_scope
      ),
      undef
    );
  };
};

describe 'Sentry::Instrumentation::Web::Request::RootSpan' => sub {
  before each => sub {
    fresh_scopes();
    Sentry::SDK->init({
      dsn                => 'https://key@sentry.example.com/1',
      transport          => Sentry::Transport::Memory->new,
      traces_sample_rate => 1,
    });
  };

  after each => sub { Sentry::SDK->close };

  my $start = sub ($capture) {
    return Sentry::Instrumentation::Web::Request::RootSpan->start(
      Sentry::Internal::CallContext->current,
      $capture,
      {
        isolation => Sentry::Scope->get_isolation_scope,
        current   => Sentry::Scope->get_current_scope,
        name      => 'GET /',
        source    => Sentry::Internal::TransactionSource::URL,
        origin    => 'auto.http',
      }
    );
  };

  it 'records an http.server span' => sub {
    my $span = $start->(env_capture())->span;

    is_deeply [$span->is_recording, $span->get_attribute('sentry.op')],
      [!!1, 'http.server'];
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/#traceoptionsrequests
  it 'records none for OPTIONS requests' => sub {
    my $span = $start->(env_capture(REQUEST_METHOD => 'OPTIONS'))->span;

    is $span->is_recording, !!0;
  };

  it 'leaves the current scope without span when dropped' => sub {
    my $root = $start->(env_capture());
    Sentry::Scope->get_current_scope->set_span($root->span);

    is_deeply [$root->drop->span, Sentry::Scope->get_current_scope->span],
      [undef, undef];
  };
};

runtests;
