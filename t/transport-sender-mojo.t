use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Capture::Tiny qw(capture_stderr);
use Mock::Mojo::Response;
use Mock::Mojo::UserAgent;
use Mock::Sentry::Sender;
use Mojo::IOLoop;
use Mojo::Server::Daemon;
use Mojo::UserAgent ();
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Transport::Http;
use Sentry::Transport::Sender::Mojo;
use Sentry::Transport::State;
use Time::HiRes;

sub send_event ($transport, $event = {}) {
  return $transport->send_envelope(
    Sentry::Envelope->for_event($event, $transport->dsn));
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
  return on_ticks(sub { Sentry::Transport::Sender::Mojo->is_usable }, $cb);
}

# A Sentry receiving envelopes
sub sentry ($received) {
  my $app = Mojolicious->new;
  $app->log->level('fatal');
  $app->routes->post(
    '/api/1/envelope' => sub ($c) {
      push $received->@*,
        Mock::Sentry::Sender::parse_envelope($c->req->body)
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

describe 'Sentry::Transport::Sender::Mojo' => sub {
  my ($http, $blocking, $transport);

  # [requests of the loop sender in the background, of the blocking one]
  my $sent = sub () {
    return [scalar $http->requests->@*, scalar $blocking->requests->@*];
  };

  before each => sub {
    Sentry::Transport::Sender::Mojo->reset_process_state;
    Sentry::Transport::State->reset_all;
    $http      = Mock::Mojo::UserAgent->new(defer => 1);
    $blocking  = Mock::Sentry::Sender->new;
    $transport = Sentry::Transport::Http->new(
      dsn          => Sentry::DSN->parse('https://key@sentry.example.com/1'),
      _sender      => $blocking,
      _loop_sender => Sentry::Transport::Sender::Mojo->new(_http => $http),
    );
  };

  after each => sub {
    $http->respond;
  };

  it 'sends in the background of a running loop' => sub {
    in_loop(sub { send_event($transport) });

    is_deeply $sent->(), [1, 0];
  };

  it 'leaves sending to the blocking sender outside of the loop' => sub {
    send_event($transport);

    is_deeply $sent->(), [0, 1];
  };

  it 'leaves sending to the blocking sender until the loop iterated' => sub {
    on_ticks(sub { send_event($transport) }, sub { send_event($transport) });

    is_deeply $sent->(), [1, 1];
  };

  it 'rejects requests beyond 30 pending' => sub {
    my $stderr = capture_stderr {
      in_loop(sub { send_event($transport) for 1 .. 31 });
    };

    is_deeply [$sent->(), $stderr =~ /Too many envelopes pending/ ? 1 : 0],
      [[30, 0], 1];
  };

  it 'hands its responses to the transport' => sub {
    $http->next_response(response(code => 503));
    my $stderr = capture_stderr {
      in_loop(sub { send_event($transport) });
      $http->respond;
    };

    like $stderr, qr/Error: 503, suspending/;
  };

  describe 'if Mojolicious does not work as expected' => sub {
    it
      'warns once about missing API and leaves sending to the blocking sender'
      => sub {
        no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
        local *{'Mojo::Headers::header'};

        my $stderr = capture_stderr {
          in_loop(sub { send_event($transport) for 1 .. 2 });
        };

        is_deeply [$sent->(), [$stderr =~ /lacks header/g]],
        [[0, 2], ['lacks header']];
      };

    it
      'warns once if posting dies and leaves sending to the blocking sender' =>
      sub {
        no warnings 'redefine';
        local *Mock::Mojo::UserAgent::post = sub { die "broken\n" };

        my $stderr = capture_stderr {
          in_loop(sub { send_event($transport) for 1 .. 2 });
        };

        is_deeply [$sent->(), [$stderr =~ /broken/g]], [[0, 2], ['broken']];
      };
  };

  it 'leaves sending to the blocking sender without Mojo::UserAgent' => sub {
    delete local $INC{'Mojo/UserAgent.pm'};
    in_loop(sub { send_event($transport) });

    is_deeply $sent->(), [0, 1];
  };

  it 'counts a response it cannot read as failure and gives up' => sub {
    no warnings 'redefine';
    local *Mock::Mojo::Response::code = sub { die "drift\n" };
    my $stderr = capture_stderr {
      in_loop(sub { send_event($transport) });
      $http->respond;
    };
    my ($usable)
      = in_loop(sub { Sentry::Transport::Sender::Mojo->is_usable });

    is_deeply [
      $sent->(), $usable,
      [$stderr =~ /Reading the response failed: drift/g],
      $stderr =~ /Error: unreadable response/ ? 1 : 0,
      ],
      [[1, 0], 0, ['Reading the response failed: drift'], 1];
  };

  it 'verifies certificates whatever MOJO_INSECURE says' => sub {
    local $ENV{MOJO_INSECURE} = 1;
    is(Sentry::Transport::Sender::Mojo->new->_http->insecure, 0);
  };

  describe 'after a fork' => sub {
    it 'starts with fresh pending requests' => sub {
      in_loop(sub { send_event($transport) for 1 .. 30 });

      local $$ = $$ + 1;
      my $started = Time::HiRes::time;
      my $flushed = Sentry::Transport::Sender::Mojo->flush(5);
      my $waited  = Time::HiRes::time - $started;
      in_loop(sub { send_event($transport) });

      is_deeply [$flushed, $waited < 1, $sent->()], [1, 1, [31, 0]];
    };

    it 'leaves sending to the blocking sender in the loop of the parent' =>
      sub {
        in_loop(sub {
          send_event($transport);
          local $$ = $$ + 1;
          send_event($transport);
        });

        is_deeply $sent->(), [1, 1];
      };

    it 'ignores responses to requests of the parent' => sub {
      in_loop(sub { send_event($transport) });
      local $$ = $$ + 1;
      $http->next_response(response(code => 503));
      $http->respond;
      send_event($transport);

      is_deeply $sent->(), [1, 1];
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
        ),
        _sender => $blocking,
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

    it 'delivers events although the loop is blocked for a while' => sub {
      my $stderr = capture_stderr {
        in_loop(sub {
          send_event($transport, { message => 'blocked' });

          # A handler making a synchronous call
          Time::HiRes::sleep(1.5);
        });
        $transport->flush(5);
      };

      is_deeply [\@received, $stderr], [[{ message => 'blocked' }], ''];
    };
  };

  it 'flush() gives up after the timeout' => sub {
    in_loop(sub { send_event($transport) });

    my $started = Time::HiRes::time;
    my $flushed = Sentry::Transport::Sender::Mojo->flush(0.2);
    my $waited  = Time::HiRes::time - $started;

    is_deeply [$flushed, $waited >= 0.2 && $waited < 1], [!!0, 1];
  };
};

runtests;
