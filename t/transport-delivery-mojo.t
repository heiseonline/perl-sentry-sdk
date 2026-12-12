use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Local::Capture     qw(stderr_of);
use IO::Compress::Gzip qw(gzip);
use Local::HttpServer;
use Mock::Mojo::Response;
use Mock::Mojo::UserAgent;
use Mock::Sentry::Delivery;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojo::UserAgent ();
use Local::Fork     qw(in_child);
use Local::Mock     qw(hide stub wrap);
use Mock::Mojo::Transaction;
use POSIX ();
use Sentry::Internal::Clock;
use Sentry::Internal::Deadline;
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Internal::Event;
use Sentry::Internal::Transport::Connection;
use Sentry::Transport::Http;
use Sentry::Internal::Transport::Delivery::Mojo;
use Sentry::Internal::Transport::Request;
use Sentry::Internal::Transport::State;
use Time::HiRes;
use Sentry::Internal::Process ();

# The proxy of the developer's machine must not get in the way
delete @ENV{
  qw(http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY),
  qw(no_proxy NO_PROXY)
};

sub connection (%options) {
  return Sentry::Internal::Transport::Connection->new(
    url => 'https://sentry.example.com/api/1',
    %options
  );
}

sub send_event ($transport, $event = {}) {
  return $transport->send_envelope(
    Sentry::Internal::Event->from_hash($event)->to_envelope($transport->dsn));
}

sub response (%attributes) {
  return Mock::Mojo::Response->new(
    is_error => ($attributes{code} // 200) >= 400,
    %attributes
  );
}

# Runs the callbacks on consecutive ticks of the event loop
sub on_ticks (@callbacks) {
  my @result;
  my $tick;
  $tick = sub {
    my $cb = shift @callbacks;
    @result = $cb->();
    return Mojo::IOLoop->next_tick($tick) if @callbacks;
    undef $tick;
    Mojo::IOLoop->stop;
  };
  Mojo::IOLoop->next_tick($tick);
  Mojo::IOLoop->start;
  return @result;
}

# Runs $cb in an event loop the sender has seen iterating
sub in_loop ($cb) {
  return on_ticks(
    sub { Sentry::Internal::Transport::Delivery::Mojo->is_usable }, $cb);
}

# Whether requests are pending in the background
sub busy () {
  return !Sentry::Internal::Transport::Delivery::Mojo->is_idle;
}

# The response the delivery makes of what the user agent answered
sub response_to ($res) {
  my $delivery = Sentry::Internal::Transport::Delivery::Mojo->new(
    user_agent => Mock::Mojo::UserAgent->new(next_response => $res),
    connection => connection()
  );
  my $dsn = Sentry::DSN->parse('https://key@sentry.example.com/1')->value;
  my $response;
  in_loop(sub {
    $delivery->send(Sentry::Internal::Transport::Request->new(
      url     => $dsn->to_string,
      headers => {},
      body    =>
        Sentry::Internal::Event->from_hash({})->to_envelope($dsn)->serialize,
      envelope    => 'not used',
      on_response => sub ($received, $) { $response = $received },
    ));
  });
  return $response;
}

# A Sentry receiving envelopes
sub sentry ($received) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->routes->post(
    '/api/1/envelope' => sub ($c) {
      push $received->@*,
        Mock::Sentry::Delivery::parse_envelope($c->req->body)
        ->{items}[0]{payload};
      $c->render(json => { id => 'x' });
    }
  );
  my $daemon = Mojo::Server::Daemon->new(
    app    => $app,
    listen => ['http://127.0.0.1'],
    silent => 1,
  )->start;
  return $daemon;
}

describe 'Sentry::Internal::Transport::Delivery::Mojo' => sub {
  my ($http, $blocking, $transport);

  # [requests of the loop sender in the background, of the blocking one]
  my $sent = sub () {
    return [scalar $http->requests->@*, scalar $blocking->requests->@*];
  };

  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
    $http      = Mock::Mojo::UserAgent->new(defer => 1);
    $blocking  = Mock::Sentry::Delivery->new;
    $transport = Sentry::Transport::Http->new(
      dsn      => Sentry::DSN->parse('https://key@sentry.example.com/1')->value,
      delivery => $blocking,
      loop_delivery => Sentry::Internal::Transport::Delivery::Mojo->new(
        user_agent => $http,
        connection => connection()
      ),
    );
  };

  after each => sub {
    $http->respond;
  };

  it 'sends in the background of a running loop' => sub {
    in_loop(sub { send_event($transport) });

    is_deeply $sent->(), [1, 0];
  };

  # The idle flusher of Mojolicious::Plugin::SentrySDK: nothing alongside
  # a pending request, and no connection kept for a minute of nothing
  it 'tells whether requests are pending' => sub {
    my @idle;
    in_loop(sub {
      push @idle, Sentry::Internal::Transport::Delivery::Mojo->is_idle;
      send_event($transport);
      push @idle, Sentry::Internal::Transport::Delivery::Mojo->is_idle;
    });
    $http->respond;

    is_deeply [@idle, Sentry::Internal::Transport::Delivery::Mojo->is_idle],
      [!!1, !!0, !!1];
  };

  it 'closes the connection of requests sent without keep-alive' => sub {
    in_loop(sub {
      send_event($transport);
      Sentry::Internal::Transport::Delivery::Mojo->without_keep_alive(
        sub { send_event($transport) });
      send_event($transport);
    });

    is_deeply [map { $_->{headers}{Connection} } $http->requests->@*],
      [undef, 'close', undef];
  };

  it 'leaves sending to the blocking sender outside of the loop' => sub {
    send_event($transport);

    is_deeply $sent->(), [0, 1];
  };

  # A process exiting from inside its loop (e.g. a prefork worker whose
  # manager is gone) leaves the loop's reactor saying it runs, though
  # nothing runs it anymore
  it 'leaves sending at exit to the blocking sender, though the loop says '
    . 'it runs' => sub {
      in_loop(sub { });
      stub('Mojo::IOLoop', 'is_running', sub (@) { !!1 });
      stub('Sentry::Internal::Transport::Delivery::Mojo',
        'is_exiting', sub () { !!1 });
      send_event($transport);

      is_deeply $sent->(), [0, 1];
    };

  # Its last callbacks may run once it stopped; the process waits for them
  # at exit, where the blocking sender takes over
  it 'sends in the background of a loop stopping gracefully, until exit' =>
    sub {
      in_loop(sub { });
      Sentry::Internal::Transport::Delivery::Mojo->loop_stops_gracefully;
      send_event($transport);
      my $before_exit = $sent->();
      stub('Sentry::Internal::Transport::Delivery::Mojo',
        'is_exiting', sub () { !!1 });
      send_event($transport);

      is_deeply [$before_exit, $sent->()], [[1, 0], [1, 1]];
    };

  it 'leaves sending to the blocking sender until the loop iterated' => sub {
    on_ticks(sub { send_event($transport) }, sub { send_event($transport) });

    is_deeply $sent->(), [1, 1];
  };

  it 'rejects requests beyond 30 pending, and the transport is unhealthy' =>
    sub {
      my @healthy;
      my $stderr = stderr_of {
        in_loop(sub {
          send_event($transport) for 1 .. 29;
          push @healthy, $transport->is_healthy;
          send_event($transport) for 1 .. 2;
          push @healthy, $transport->is_healthy;
        });
      };

      is_deeply [$sent->(), !!($stderr =~ /Too many envelopes pending/),
        @healthy],
      [[30, 0], !!1, !!1, !!0];
    };

  it 'hands its responses to the transport' => sub {
    $http->next_response(response(code => 503));
    my $stderr = stderr_of {
      in_loop(sub { send_event($transport) });
      $http->respond;
    };

    like $stderr, qr/Sentry rejected envelope: 503/;
  };

  describe 'retrying' => sub {
    my ($later, @due, $now);

    # The retries wait for the example instead of their pause, which the
    # system's clock (of deadlines) then skips
    before each => sub {
      @due = ();
      $now = Sentry::Internal::Clock::system_monotonic();
      stub('Sentry::Internal::Clock',  'system_monotonic', sub () {$now});
      stub('Sentry::Internal::Random', 'random',           sub () {0.5});
      $later = stub('Sentry::Internal::Transport::Delivery::Mojo',
        'retry_timer',
        sub ($sender, $seconds, $cb) { push @due, [$seconds, $cb] });
      $http->defer(0);
    };

    my $run_due = sub () {
      while (my $due = shift @due) {
        $now += $due->[0];
        $due->[1]->();
      }
    };
    my $refused = sub () {
      return response(code => undef,
        error => { message => 'Connection refused' });
    };
    my $paused = sub () {
      return [map { $_->[1] } $later->calls->@*];
    };

    # The idle flusher's request would otherwise keep its connection open
    # as long as a kept one, once it failed
    it 'sends a retry without keep-alive as the request was' => sub {
      $http->responses([$refused->(), response()]);
      in_loop(sub {
        Sentry::Internal::Transport::Delivery::Mojo->without_keep_alive(
          sub { send_event($transport) });
      });
      $run_due->();

      is_deeply [map { $_->{headers}{Connection} } $http->requests->@*],
        ['close', 'close'];
    };

    it 'sends again after the pause, pending until then' => sub {
      $http->responses([$refused->(), response()]);
      in_loop(sub { send_event($transport) });
      my @before = ($sent->(), busy());
      $run_due->();

      is_deeply [
        @before, $sent->(), $paused->(), busy(),
        $transport->client_reports->discarded_events
        ],
        [[1, 0], !!1, [2, 0], [0.2], !!0, []];
    };

    # An envelope outlives an outage of half a minute
    it 'backs off for 30 seconds, then counts the envelope lost' => sub {
      $http->next_response($refused->());
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) });
        $run_due->();
      };

      is_deeply [
        $sent->(),
        $paused->(),
        [$stderr =~ /WARNING: Sending envelope failed/g],
        $transport->client_reports->discarded_events
        ],
        [
          [8,   0],
          [0.2, 0.4, 0.8, 1.6, 3.2, 6.4, 12.8],
          ['WARNING: Sending envelope failed'],
          [{ reason => 'network_error', category => 'error', quantity => 1 }]
        ];
    };

    # Spec: foundations/transport/rate-limiting/#rate-limit-enforcement
    it 'gives up a retry once another request learned of a rate limit' =>
      sub {
        my $limited = response(code => 429);
        $limited->headers->header('X-Sentry-Rate-Limits' => '60:error:key');
        $http->responses([$refused->(), $limited]);
        stderr_of {
          in_loop(sub { send_event($transport) for 1 .. 2 });
          $run_due->();
        };

        is_deeply [
          $sent->(), $paused->(),
          $transport->client_reports->discarded_events
        ],
        [
          [2, 0], [0.2],
          [{ reason => 'network_error', category => 'error', quantity => 1 }]
        ];
      };

    it 'does not retry what Sentry answered' => sub {
      $http->next_response(response(code => 503));
      stderr_of {
        in_loop(sub { send_event($transport) })
      };

      is_deeply [$sent->(), $paused->()], [[1, 0], []];
    };

    it 'ends the request if scheduling the retry dies' => sub {
      $http->responses([$refused->()]);
      stub('Sentry::Internal::Transport::Delivery::Mojo',
        'retry_timer', sub (@) { die "no timer\n" });
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) })
      };

      is_deeply [
        $sent->(), [$stderr =~ /Retrying failed: no timer/g],
        busy(),    $transport->client_reports->discarded_events
        ],
        [
          [1, 0], ['Retrying failed: no timer'],
          !!0,
          [{ reason => 'network_error', category => 'error', quantity => 1 }]
        ];
    };

    it 'counts the envelope lost and gives up if posting again dies' => sub {
      $http->responses([$refused->()]);
      my $posts = 0;
      wrap(
        'Mock::Mojo::UserAgent',
        'post',
        sub ($post, @arguments) {
          die "broken\n" if ++$posts > 1;
          return $post->(@arguments);
        }
      );
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) });
        $run_due->();
      };
      my ($usable)
        = in_loop(
          sub { Sentry::Internal::Transport::Delivery::Mojo->is_usable });

      is_deeply [
        $posts,                                       $usable,
        [$stderr =~ /Sending again failed: broken/g], busy(),
        $transport->client_reports->discarded_events
        ],
        [
          2, !!0, ['Sending again failed: broken'],
          !!0,
          [{ reason => 'network_error', category => 'error', quantity => 1 }]
        ];
    };

    # Without reset event the reset drops the timer, which the stub is not
    it 'forgets a retry due in a loop since reset' => sub {
      my $emits_reset;
      Mojo::IOLoop->singleton->once(reset => sub { $emits_reset = 1 });
      Mojo::IOLoop->reset;
      return pass 'Mojolicious emits no reset event' if !$emits_reset;

      $http->responses([$refused->(), response()]);
      in_loop(sub { send_event($transport) });
      stderr_of { Mojo::IOLoop->reset };
      $run_due->();

      is_deeply $sent->(), [1, 0];
    };

    describe 'tells transient failures from final ones' => sub {
      my $transient = sub ($message, $code = undef) {
        return response_to(
          response(code => $code, error => { message => $message }))
          ->is_transient;
      };

      it 'connecting, resets, closes and timeouts are transient' => sub {
        my @errors = (
          (
            map { local $! = $_; "$!" } POSIX::ECONNREFUSED(),
            POSIX::ECONNRESET(), POSIX::EHOSTUNREACH(), POSIX::ETIMEDOUT()
          ),
          'Connect timeout',
          "Can't connect: Connection refused",
          'Premature connection close',
          'Inactivity timeout',
          'Request timeout',
        );

        is_deeply [map { $transient->($_) } @errors], [(!!1) x @errors];
      };

      it 'name resolution, TLS failures, limits and answers are final' =>
        sub {
          is_deeply [
            $transient->(
            'SSL connect attempt failed error:0A000086:SSL routines::certificate verify failed'
            ),
            $transient->('Maximum message size exceeded'),
            $transient->(
              "Can't connect: nodename nor servname provided, or not known"),
            $transient->("Can't resolve: no such host"),
            $transient->('Service Unavailable', 503),
          ],
          [!!0, !!0, !!0, !!0, !!0];
        };
    };

    # A handler blocking the loop lets the timeouts expire as well, so only
    # they leave the backoff alone
    it 'tells failures that say nothing about Sentry' => sub {
      my @errors = (
        'Connect timeout',
        'Inactivity timeout',
        'Request timeout',
        "Can't connect: Connection refused",
        'Premature connection close',
      );

      is_deeply [
        map {
          response_to(response(error => { message => $_ }))->inconclusive
        } @errors
        ],
        [!!1, !!1, !!1, !!0, !!0];
    };
  };

  it 'pauses before a retry on a timer of the loop' => sub {
    my $started = Time::HiRes::time;
    my $paused;
    Sentry::Internal::Transport::Delivery::Mojo->new(
      connection => connection())
      ->retry_timer(0.05, sub { $paused = Time::HiRes::time - $started });
    Mojo::IOLoop->one_tick
      while !defined $paused && Time::HiRes::time - $started < 5;

    is_deeply [defined $paused, $paused >= 0.04], [!!1, !!1];
  };

  describe 'at exit' => sub {
    my $refused_then = sub (@responses) {
      stub('Sentry::Internal::Random', 'random', sub () {0.5});
      $http->defer(0);
      $http->responses([
        response(code => undef, error => { message => 'Connection refused' }),
        @responses
      ]);
      stderr_of {
        in_loop(sub { send_event($transport) })
      };
      stub('Sentry::Internal::Transport::Delivery::Mojo',
        'is_exiting', sub () { !!1 });
    };
    my $flush = sub ($seconds) {
      my $flushed;
      stderr_of {
        $flushed = Sentry::Internal::Transport::Delivery::Mojo->flush(
          Sentry::Internal::Deadline->after($seconds));
      };
      return $flushed;
    };

    # shutdown_timeout bounds the exit: waiting for a retry it ends before
    # would only delay it, losing the envelope all the same
    it
      'gives up a retry due after the deadline, counting the envelope lost' =>
      sub {
        $refused_then->();
        my $flushed = $flush->(0.1);

        is_deeply [
          $flushed,  busy(),
          $sent->(), $transport->client_reports->discarded_events
        ],
        [
          !!1, !!0, [1, 0],
          [{ reason => 'network_error', category => 'error', quantity => 1 }]
        ];
      };

    it 'waits for a retry due before the deadline' => sub {
      $refused_then->(response());
      my $flushed = $flush->(5);

      is_deeply [$flushed, $sent->(),
        $transport->client_reports->discarded_events],
        [!!1, [2, 0], []];
    };
  };

  it 'retries a connection closed without response, losing nothing' => sub {
    my $server = Local::HttpServer->start('', Local::HttpServer->ok);
    stub('Sentry::Internal::Transport::Delivery::Mojo',
      'retry_timer',
      sub ($sender, $seconds, $cb) { Mojo::IOLoop->timer(0 => $cb) });
    my $transport = Sentry::Transport::Http->new(
      dsn =>
        Sentry::DSN->parse('http://key@127.0.0.1:' . $server->port . '/1')
        ->value,
      delivery => $blocking,
    );
    in_loop(sub { send_event($transport) });
    my $flushed = Sentry::Internal::Transport::Delivery::Mojo->flush(
      Sentry::Internal::Deadline->after(5));

    is_deeply [
      $flushed,  scalar $server->requests->@*,
      $sent->(), $transport->client_reports->discarded_events
      ],
      [!!1, 2, [0, 0], []];
  };

  describe 'if Mojolicious does not work as expected' => sub {
    it
      'warns once about missing API and leaves sending to the blocking sender'
      => sub {
        hide('Mojo::Headers', 'header');

        my $stderr = stderr_of {
          in_loop(sub { send_event($transport) for 1 .. 2 });
        };

        is_deeply [$sent->(), [$stderr =~ /lacks header/g]],
        [[0, 2], ['lacks header']];
      };

    it 'warns once if asking the loop dies and leaves sending to the blocking'
      . ' sender' => sub {
        stub('Mojo::IOLoop', 'is_running', sub (@) { die "broken\n" });

        my $stderr = stderr_of { send_event($transport) for 1 .. 2 };

        is_deeply [$sent->(), [$stderr =~ /Checking the loop failed: broken/g]],
        [[0, 2], ['Checking the loop failed: broken']];
      };

    it
      'warns once if posting dies and leaves sending to the blocking sender' =>
      sub {
        stub('Mock::Mojo::UserAgent', 'post', sub (@) { die "broken\n" });

        my $stderr = stderr_of {
          in_loop(sub { send_event($transport) for 1 .. 2 });
        };

        is_deeply [$sent->(), [$stderr =~ /broken/g]], [[0, 2], ['broken']];
      };
  };

  describe 'if the application did not load Mojo::UserAgent' => sub {
    my $load = sub ($source) {

      # Not with delete local: a failed require leaves a read-only entry
      my $loaded = delete $INC{'Mojo/UserAgent.pm'};
      local @INC = (
        sub ($hook, $file) {
          return if $file ne 'Mojo/UserAgent.pm';
          open my $fh, '<', \$source or die $!;
          return $fh;
        },
        @INC
      );
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) })
      };
      my $loaded_again = !!delete $INC{'Mojo/UserAgent.pm'};
      $INC{'Mojo/UserAgent.pm'} = $loaded;
      return [$sent->(), $loaded_again, $stderr];
    };

    it 'loads it, as part of Mojolicious' => sub {
      is_deeply $load->('1;'), [[1, 0], !!1, ''];
    };

    it 'leaves sending to the blocking sender if loading fails' => sub {
      my ($sent, undef, $stderr) = $load->('die "broken\n";')->@*;

      is_deeply [$sent, $stderr =~ /Loading Mojo::UserAgent failed: broken/],
        [[0, 1], 1];
    };
  };

  it 'leaves https to the blocking sender if Mojo cannot do TLS' => sub {
    stub('Mojo::IOLoop::TLS', 'can_tls', sub (@) {0});
    my $stderr = stderr_of {
      in_loop(sub { send_event($transport) for 1 .. 2 })
    };

    is_deeply [$sent->(), [$stderr =~ /IO::Socket::SSL 2.009\+ required/g]],
      [[0, 2], ['IO::Socket::SSL 2.009+ required']];
  };

  # The API it relies on drifted: a failure of the SDK, not of the network
  it 'counts a response it cannot read as failure of the SDK and gives up' =>
    sub {
      stub('Mock::Mojo::Response', 'code', sub (@) { die "drift\n" });
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) });
        $http->respond;
      };
      my ($usable)
      = in_loop(sub { Sentry::Internal::Transport::Delivery::Mojo->is_usable });

      is_deeply [
        $sent->(),
        $usable,
        [$stderr =~ /Reading the response failed: drift/g],
        $transport->client_reports->discarded_events,
        Sentry::Internal::Transport::State->for_dsn($transport->dsn)
        ->backoff->failures
      ],
      [
        [1, 0],
        !!0,
        ['Reading the response failed: drift'],
        [{
          reason => 'internal_sdk_error', category => 'error', quantity => 1 }],
        0
      ];
    };

  describe 'configures its user agent' => sub {
    local @ENV{
      qw(MOJO_INSECURE MOJO_MAX_REDIRECTS MOJO_CA_FILE MOJO_INACTIVITY_TIMEOUT)}
      = (1, 3, '/env-ca.pem', 300);

    my $configured = sub (%options) {
      my $ua = Sentry::Internal::Transport::Delivery::Mojo->new(
        connection => connection(%options))->user_agent;
      return {
        insecure           => $ua->insecure,
        max_redirects      => $ua->max_redirects,
        ca                 => $ua->ca,
        proxy              => [$ua->proxy->http, $ua->proxy->https],
        max_connections    => $ua->max_connections,
        connect_timeout    => $ua->connect_timeout,
        request_timeout    => $ua->request_timeout,
        inactivity_timeout => $ua->inactivity_timeout,
        $ua->can('tls_options')
        ? (verify_mode => $ua->tls_options->{SSL_verify_mode})
        : (),
      };
    };
    my %verify
      = Mojo::UserAgent->can('tls_options') ? (verify_mode => 1) : ();

    it 'with the connection, nothing of the environment' => sub {
      is_deeply [
        $configured->(),
        $configured->(
          ca_certs    => '/ca.pem',
          https_proxy => 'http://proxy.example.com'
        )
        ],
        [
          {
            insecure           => 0,
            max_redirects      => 0,
            ca                 => undef,
            proxy              => [undef, undef],
            max_connections    => 1,
            connect_timeout    => 10,
            request_timeout    => 30,
            inactivity_timeout => 30,
            %verify
          },
          {
            insecure           => 0,
            max_redirects      => 0,
            ca                 => '/ca.pem',
            proxy              => [('http://proxy.example.com') x 2],
            max_connections    => 1,
            connect_timeout    => 10,
            request_timeout    => 30,
            inactivity_timeout => 30,
            %verify
          },
        ];
    };
  };

  describe 'never keeps a response body' => sub {

    # [status, body size, whether it asked for compression]
    my $response_to = sub ($status_line, @headers) {
      gzip \('0' x 1_000_000) => \my $compressed;
      my $server
        = Local::HttpServer->start(join "\r\n", $status_line, @headers,
          'Content-Length: ' . length $compressed,
          '', $compressed);
      my $ua = Sentry::Internal::Transport::Delivery::Mojo->new(
        connection => connection(url => $server->url('/api/1')))->user_agent;

      my $res;
      $ua->post(
        $server->url('/api/1/envelope/') => {} => 'envelope' => sub ($, $tx) {
          $res = $tx->res;
          Mojo::IOLoop->stop;
        }
      );
      my $timeout = Mojo::IOLoop->timer(5 => sub { Mojo::IOLoop->stop });
      Mojo::IOLoop->start;
      Mojo::IOLoop->remove($timeout);

      $server->finish;
      return [
        $res->code,
        $res->content->is_multipart ? 'multipart' : $res->content->body_size,
        !!(($server->requests->[0] // '') =~ /^Accept-Encoding:/mi)
      ];
    };

    use constant OK => 'HTTP/1.1 200 OK';

    it 'nor decompresses it' => sub {
      is_deeply $response_to->(OK, 'Content-Encoding: gzip'), [200, 0, !!0];
    };

    it 'nor parses its parts' => sub {
      is_deeply $response_to->(OK,
        'Content-Type: multipart/mixed; boundary=x'), [200, 0, !!0];
    };

    it 'nor that of the response after an informational one' => sub {
      is_deeply $response_to->(
        "HTTP/1.1 100 Continue\r\n\r\n" . OK,
        'Content-Encoding: gzip'
        ),
        [200, 0, !!0];
    };
  };

  describe 'counting pending requests' => sub {
    it 'forgets those a reset of the loop dropped' => sub {
      my $emits_reset;
      Mojo::IOLoop->singleton->once(reset => sub { $emits_reset = 1 });
      Mojo::IOLoop->reset;
      return pass 'Mojolicious emits no reset event' if !$emits_reset;

      in_loop(sub { send_event($transport) for 1 .. 30 });
      stderr_of { Mojo::IOLoop->reset };
      in_loop(sub { send_event($transport) });

      is_deeply $sent->(), [31, 0];
    };

    # The delivery contract: every request taken gets its response
    it 'counts those a reset of the loop dropped as lost' => sub {
      my $emits_reset;
      Mojo::IOLoop->singleton->once(reset => sub { $emits_reset = 1 });
      Mojo::IOLoop->reset;
      return pass 'Mojolicious emits no reset event' if !$emits_reset;

      in_loop(sub { send_event($transport) for 1 .. 2 });
      my $stderr = stderr_of { Mojo::IOLoop->reset };

      is_deeply [
        $transport->client_reports->discarded_events,
        Sentry::Internal::Transport::State->for_dsn($transport->dsn)
          ->backoff->failures
        ],
        [[{ reason => 'network_error', category => 'error', quantity => 2 }],
          0];
    };

    it 'counts those that outlived their timeouts as lost' => sub {
      in_loop(sub { send_event($transport) for 1 .. 2 });
      my $later = Sentry::Internal::Clock::system_monotonic() + 100;
      stub('Sentry::Internal::Clock', 'system_monotonic', sub () {$later});
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) })
      };

      is_deeply [
        $transport->client_reports->discarded_events,
        Sentry::Internal::Transport::State->for_dsn($transport->dsn)
          ->backoff->failures
        ],
        [[{ reason => 'network_error', category => 'error', quantity => 2 }],
          0];
    };

    it 'forgets those that outlived their timeouts' => sub {
      in_loop(sub { send_event($transport) for 1 .. 30 });
      my $later = Sentry::Internal::Clock::system_monotonic() + 100;
      stub('Sentry::Internal::Clock', 'system_monotonic', sub () {$later});
      stderr_of {
        in_loop(sub { send_event($transport) })
      };

      is_deeply $sent->(), [31, 0];
    };
  };

  describe 'after a fork' => sub {
    it 'starts with fresh pending requests' => sub {
      in_loop(sub { send_event($transport) for 1 .. 30 });

      # Waiting for the parent's requests would take the whole 5 seconds
      is_deeply [
        in_child(sub {
          my $started = Time::HiRes::time;
          my $flushed = Sentry::Internal::Transport::Delivery::Mojo->flush(
            Sentry::Internal::Deadline->after(5));
          my $waited = Time::HiRes::time - $started;
          in_loop(sub { send_event($transport) });
          ($flushed, $waited < 4, $sent->());
        })
        ],
        [!!1, !!1, [31, 0]];
    };

    it 'leaves sending to the blocking sender in the loop of the parent' =>
      sub {
        my $child;
        in_loop(sub {
          send_event($transport);
          $child = in_child(sub { send_event($transport); $sent->() });
        });

        is_deeply [$child, $sent->()], [[1, 1], [1, 0]];
      };

    it 'ignores responses to requests of the parent' => sub {
      in_loop(sub { send_event($transport) });

      is_deeply [
        in_child(sub {
          $http->next_response(response(code => 503));
          $http->respond;
          send_event($transport);
          $sent->();
        })
        ],
        [[1, 1]];
    };
  };

  describe 'with a Sentry' => sub {
    my (@received, $daemon);

    before each => sub {
      @received  = ();
      $daemon    = sentry(\@received);
      $transport = Sentry::Transport::Http->new(
        dsn => Sentry::DSN->parse(
          'http://key@127.0.0.1:' . $daemon->ports->[0] . '/1'
        )->value,
        delivery => $blocking,
      );
    };

    it 'flush() waits for pending events' => sub {
      my ($result)
        = in_loop(sub { send_event($transport, { message => 'in loop' }) });
      my $received_before_flush = scalar @received;

      my $flushed = $transport->flush(5);

      is_deeply [$result, $received_before_flush, $flushed, \@received],
        [undef, 0, 1, [{ message => 'in loop' }]];
    };

    it 'flush() at exit waits for pending events, though the loop says it '
      . 'runs' => sub {
        in_loop(sub { send_event($transport, { message => 'in loop' }) });
        stub('Mojo::IOLoop', 'is_running', sub (@) { !!1 });
        stub('Sentry::Internal::Transport::Delivery::Mojo',
          'is_exiting', sub () { !!1 });
        my $flushed = $transport->flush(5);

        is_deeply [$flushed, \@received], [1, [{ message => 'in loop' }]];
      };

    it 'delivers events although the loop is blocked for a while' => sub {
      my $stderr = stderr_of {
        in_loop(sub {
          send_event($transport, { message => 'blocked' });

          # A handler making a synchronous call, longer than the 1 second
          # timeouts that made the transport drop events; that the
          # timeouts are longer still, the user agent's configuration shows
          Time::HiRes::sleep(1.5);
        });
        in_loop(sub { send_event($transport, { message => 'afterwards' }) });
        $transport->flush(5);
      };

      # Both requests run at once, so either may arrive first
      my @by_message = sort { $a->{message} cmp $b->{message} } @received;
      is_deeply [
        \@by_message, $stderr,
        $transport->client_reports->discarded_events
        ],
        [[{ message => 'afterwards' }, { message => 'blocked' }], '', []];
    };
  };

  it 'keeps one connection of those of requests sent at once' => sub {
    my (%remote_ports, $open);
    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->routes->post(
      '/api/1/envelope' => sub ($c) {
        my $id = $c->tx->connection;
        if (!$remote_ports{ $c->tx->remote_port }++) {
          $open++;
          Mojo::IOLoop->stream($id)->on(close => sub { $open-- });
        }
        $c->render(json => { id => 'x' });
      }
    );
    my $daemon = Mojo::Server::Daemon->new(
      app    => $app,
      listen => ['http://127.0.0.1'],
      silent => 1,
    )->start;
    my $transport = Sentry::Transport::Http->new(
      dsn => Sentry::DSN->parse(
        'http://key@127.0.0.1:' . $daemon->ports->[0] . '/1'
      )->value,
      delivery => $blocking,
    );

    in_loop(sub { send_event($transport) for 1 .. 3 });
    $transport->flush(5);

    # The closed connections reach the server
    my $timer = Mojo::IOLoop->timer(0.2 => sub { Mojo::IOLoop->stop });
    Mojo::IOLoop->start;
    Mojo::IOLoop->remove($timer);

    is_deeply [scalar keys %remote_ports, $open], [3, 1];
  };

  it 'sends right away once the application says the loop iterates' => sub {
    on_ticks(sub {
      Sentry::Internal::Transport::Delivery::Mojo->loop_iterates;
      send_event($transport);
    });

    is_deeply $sent->(), [1, 0];
  };

  it 'does not make other requests wait for a Sentry that never answers' =>
    sub {
      my $sentry    = Local::HttpServer->start(undef);
      my $transport = Sentry::Transport::Http->new(
        dsn =>
        Sentry::DSN->parse('http://key@127.0.0.1:' . $sentry->port . '/1')
        ->value,
        http_timeout => 4,
      );
      my $app = Mojolicious->new;
      $app->log->level('fatal');
      $app->routes->get(
        '/capture' => sub ($c) {
          Sentry::Internal::Transport::Delivery::Mojo->loop_iterates;
          send_event($transport, { message => 'hanging' });
          $c->render(text => 'captured');
        }
      );
      $app->routes->get('/other' => sub ($c) { $c->render(text => 'other') });
      my $daemon = Mojo::Server::Daemon->new(
        app    => $app,
        listen => ['http://127.0.0.1'],
        silent => 1,
      )->start;
      my $url = 'http://127.0.0.1:' . $daemon->ports->[0];
      my $ua  = Mojo::UserAgent->new;

      my (@bodies, $waited);
      my $started = Time::HiRes::time;
      $ua->get(
        "$url/capture" => sub ($ua, $tx) {
          push @bodies, $tx->res->body;
          $ua->get(
            "$url/other" => sub ($ua, $tx) {
              push @bodies, $tx->res->body;
              $waited = Time::HiRes::time - $started;
              Mojo::IOLoop->stop;
            }
          );
        }
      );
      my $timeout = Mojo::IOLoop->timer(5 => sub { Mojo::IOLoop->stop });
      Mojo::IOLoop->start;
      Mojo::IOLoop->remove($timeout);

      # Mojolicious 8.0 fails the pending request on reset
      stderr_of { Mojo::IOLoop->reset };
      $sentry->stop;

      # Waiting for Sentry would take http_timeout
      is_deeply [\@bodies, $waited < 3], [['captured', 'other'], 1];
    };

  describe 'with a Sentry using TLS' => sub {
    my $send_with = sub (%options) {
      my $server    = Local::HttpServer->start_tls(Local::HttpServer->ok);
      my $transport = Sentry::Transport::Http->new(
        dsn =>
          Sentry::DSN->parse('https://key@127.0.0.1:' . $server->port . '/1')
          ->value,
        delivery => $blocking,
        %options
      );
      my $stderr = stderr_of {
        in_loop(sub { send_event($transport) });
        $transport->flush(5);
      };
      $server->finish;
      return [scalar $server->requests->@*, $stderr];
    };

    it 'verifies its certificate' => sub {
      my ($received, $stderr) = $send_with->()->@*;

      is_deeply [$received, !!($stderr =~ /certificate verify failed/i)],
        [0, !!1];
    };

    it 'trusts the certificates of ca_certs' => sub {
      is_deeply $send_with->(ca_certs => Local::HttpServer->ca_file), [1, ''];
    };
  };

  it 'flush() gives up after the timeout' => sub {
    in_loop(sub { send_event($transport) });

    my $started = Time::HiRes::time;
    my $flushed = Sentry::Internal::Transport::Delivery::Mojo->flush(
      Sentry::Internal::Deadline->after(0.2));
    my $waited = Time::HiRes::time - $started;

    is_deeply [$flushed, $waited >= 0.2 && $waited < 3], [!!0, 1];
  };
};

runtests;
