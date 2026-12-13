use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use HTTP::Tiny;
use POSIX ();
use Time::HiRes ();
use Sentry::Envelope;
use Sentry::Internal::JSON qw(encode_json);
use Sentry::SDK;
use Sentry::Test::Server;

sub error_of($code) {
  return eval {
    $code->();
    1;
  }
    ? undef
    : $@ =~ s/ at \S+ line \d+\.\n\z//r;
}

# Sends from a process of its own, as a program the test runs would; the
# test's process stays free to control the server meanwhile
sub send_in_child($dsn, $message) {
  my $pid = fork // die "fork: $!";
  if (!$pid) {
    Sentry::SDK->init({ dsn => $dsn, http_timeout => 30 });
    Sentry::SDK->capture_message($message);
    POSIX::_exit(Sentry::SDK->flush(30) ? 0 : 1);
  }
  return $pid;
}

describe 'Sentry::Test::Server' => sub {
  my $server;

  before each => sub {
    $server = Sentry::Test::Server->start;
    Sentry::SDK->init({ dsn => $server->dsn });
  };

  after each => sub {
    Sentry::SDK->init;
    $server->stop;
  };

  it 'takes what the SDK sends over HTTP' => sub {
    Sentry::SDK->init({ dsn => $server->dsn, traces_sample_rate => 1 });
    Sentry::SDK->capture_message('hello');
    Sentry::SDK->start_span({ name => 'job' })->end;
    Sentry::SDK->flush;
    my ($request) = $server->requests->@*;

    is_deeply
      [
        $server->last_event->{message},
        $server->last_root_span->{name},
        [map { [map { $_->type } $_->items->@*] } $server->envelopes->@*],
        $request->{method},
        $request->{path},
        $request->{headers}{'x-sentry-auth'} =~ /\bsentry_key=public\b/,
      ],
      ['hello', 'job', [['event'], ['span']], 'POST', '/api/1/envelope/', !!1];
  };

  it 'takes gzip-compressed envelopes' => sub {
    my $bytes = join '', map { chr } map { $_ % 251 } 1 .. 40_000;
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->add_attachment({ bytes => $bytes, filename => 'dump.bin' });
      Sentry::SDK->capture_message('with a dump');
    });
    Sentry::SDK->flush;

    is_deeply
      [
        $server->requests->[0]{headers}{'content-encoding'},
        [
          map { $_->{bytes} eq $bytes } $server->attachments(
            $server->last_event,
          )->@*,
        ],
      ],
      ['gzip', [!!1]];
  };

  it 'holds responses back until released' => sub {
    $server->hold;
    my $pid = send_in_child($server->dsn, 'waiting');
    my @while_held = (
      $server->wait_for_envelopes(1),
      waitpid($pid, POSIX::WNOHANG()),
      $server->last_event->{message},
    );
    $server->release;
    waitpid $pid, 0;

    is_deeply [@while_held, $? >> 8], [!!1, 0, 'waiting', 0];
  };

  # E.g. SIGCHLD, once EV is loaded (Mojo::IOLoop takes it if installed):
  # a child of the test that ends must not fail the command. The server
  # answers only once the signal came.
  it 'waits for the answer to a command, though a signal interrupts' => sub {
    my $pid = $server->{pid};
    kill STOP => $pid;
    local $SIG{ALRM} = sub { kill CONT => $pid };
    Time::HiRes::ualarm(100_000);

    is error_of(sub { $server->hold->release }), undef;
  };

  it 'responds as told, and as Sentry again' => sub {
    $server->respond_with(status => 429, headers => { 'Retry-After' => 60 });
    my $stderr = stderr_of {
      Sentry::SDK->capture_message('limited');
      Sentry::SDK->flush;
      Sentry::SDK->capture_message('dropped by the SDK');
      Sentry::SDK->flush;
    };
    my @limited = map { $_->{message} } $server->events->@*;

    $server->respond_with;
    my $response = HTTP::Tiny->new->post($server->url . '/api/1/envelope/', {
      content => encode_json({ event_id => 'abc' }) . "\n",
    });

    is_deeply
      [
        \@limited,
        [
          $stderr =~
            /^\[Sentry::Transport::Protocol\] WARNING: (Rate limited) \(event/mg,
        ],
        $response->{status},
        $response->{content},
      ],
      [['limited'], ['Rate limited'], 200, '{"id":"abc"}'];
  };

  it 'answers with the bytes given' => sub {
    $server->respond_with(
      status => 500,
      headers => { 'Content-Type' => 'application/octet-stream' },
      body => "\xff\x00\n",
    );
    my $response = HTTP::Tiny->new->post($server->url . '/api/1/envelope/', {
      content => "{}\n",
    });

    is_deeply
      [$response->@{qw(status content)}, $response->{headers}{'content-type'}],
      [500, "\xff\x00\n", 'application/octet-stream'];
  };

  it 'warns about what is no envelope, and keeps the request' => sub {
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    HTTP::Tiny->new->post($server->url . '/api/1/envelope/', {
      content => 'not json',
    });

    my $warned = 'Sentry::Test::Server: no valid envelope to /api/1/envelope/';
    is_deeply
      [
        $server->envelopes,
        [map { $_->{body} } $server->requests->@*],
        [map { substr $_, 0, length $warned } @warnings],
      ],
      [[], ['not json'], [$warned]];
  };

  it 'takes chunked requests' => sub {
    my @chunks = (
      encode_json({}) . "\n",
      '{"type":"event","length":2}',
      "\n{}",
    );
    my $response = HTTP::Tiny->new->post($server->url . '/api/1/envelope/', {
      content => sub { shift @chunks },
    });

    is_deeply [$response->{status}, $server->events], [200, [{}]];
  };

  it 'forgets on clear what came' => sub {
    Sentry::SDK->capture_message('before');
    Sentry::SDK->flush;
    $server->clear;
    my @cleared = ($server->requests, $server->envelopes);
    Sentry::SDK->capture_message('after');
    Sentry::SDK->flush;

    is_deeply [@cleared, [map { $_->{message} } $server->events->@*]],
      [[], [], ['after']];
  };

  it 'tells when envelopes did not come in time' => sub {
    is_deeply
      [$server->wait_for_envelopes(0), $server->wait_for_envelopes(1, 0)],
      [!!1, !!0];
  };

  it 'tells which connection sent what, and when it was closed' => sub {
    my $url = $server->url . '/api/1/envelope/';
    my $kept = HTTP::Tiny->new(keep_alive => 1);
    my $event = encode_json({}) . "\n" . '{"type":"event","length":2}' . "\n{}";
    $kept->post($url, { content => $event }) for 1 .. 2;
    HTTP::Tiny->new->post($url, { content => $event }); # freed at once
    $server->wait_until(sub { $server->closed_connections->@* });
    my $while_kept = $server->closed_connections;
    undef $kept;
    $server->wait_until(sub { $server->closed_connections->@* == 2 });

    is_deeply
      [
        [map { [$_->{connection}, ref $_->{envelope}] } $server->requests->@*],
        $while_kept,
        $server->closed_connections,
      ],
      [[map { [$_, 'Sentry::Envelope'] } 1, 1, 2], [2], [2, 1]];
  };

  it 'waits until a condition holds, checked as requests come' => sub {
    my $pid = send_in_child($server->dsn, 'later');
    my $message = $server->wait_until(sub {
      ($server->last_event // {})->{message};
    });
    waitpid $pid, 0;

    is_deeply [$message, $server->wait_until(sub { 0 }, 0)], ['later', !!0];
  };

  it 'refuses what would not work' => sub {
    my @errors = map { error_of($_) }
      sub { $server->respond_with(status => 99) },
      sub { $server->respond_with(code => 500) },
      sub { $server->respond_with(headers => []) },
      sub { $server->respond_with(headers => { 'X-A' => "a\r\nX-B: b" }) },
      sub { $server->respond_with(body => "\x{20ac}") },
      sub { $server->wait_for_envelopes(1, 'long') },
      sub {
        Sentry::Test::Server->start;
        1;
      },
      sub { $server->wait_for_envelopes('some') },
      sub { $server->wait_until('ready') },
      sub { $server->wait_until(sub { 1 }, -1) };
    $server->stop;
    push @errors, error_of(sub { $server->hold });

    is_deeply \@errors, [
      q{respond_with needs an HTTP status, not '99'},
      'respond_with takes status, headers and body, not code',
      'The headers of respond_with are a hash',
      "respond_with: header names and values are bytes without line breaks, not 'a\r\nX-B: b'",
      'The body of respond_with is bytes: encode it',
      q{wait_for_envelopes needs seconds, not 'long'},
      'Keep the server start returns: freed, it stops',
      q{wait_for_envelopes needs a count, not 'some'},
      'wait_until needs a code reference',
      q{wait_until needs seconds, not '-1'},
      'Sentry::Test::Server was stopped',
    ];
  };

  it 'is stopped only by the process that started it' => sub {
    my $pid = fork // die "fork: $!";
    if (!$pid) {
      $server->stop;
      undef $server;
      POSIX::_exit(0);
    }
    waitpid $pid, 0;
    my $response = HTTP::Tiny->new->post($server->url . '/api/1/envelope/', {
      content => "{}\n",
    });

    is $response->{status}, 200;
  };

  # Debian's FCGI catches SIGTERM once loaded, and so would the server
  # forked from such a test. In a child: a stop that waits forever ends in
  # its alarm.
  it 'stops though the test catches SIGTERM' => sub {
    my $pid = fork // die "fork: $!";
    if (!$pid) {
      $SIG{TERM} = sub {};
      alarm 10;
      my $caught = Sentry::Test::Server->start;
      $caught->stop;
      POSIX::_exit(0);
    }
    waitpid $pid, 0;

    is $?, 0;
  };
};

runtests;
