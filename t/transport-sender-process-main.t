use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(stderr_of);
use IO::Handle;
use POSIX                   ();
use Sentry::Internal::Clock ();
use Sentry::Envelope        ();
use Sentry::Envelope::Item  ();
use Sentry::Test::Clock     ();
use Sentry::Internal::Transport::SenderProcess::Frame
  qw(DONE ENVELOPE FLUSH SESSIONS frame take_frames);
use Sentry::Internal::Transport::Protocol;
use Sentry::Internal::Transport::SenderProcess::Main;
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Test::More;
use Time::HiRes;

# The sender process serving a socket in this process, with a protocol and
# a delivery of the test's

# A delivery whose connection is due to be closed $closes_in seconds after
# the sender started serving: tells $log of each check, and when one closed
package Local::KeptConnection {
  use Sentry::Internal::Base -base;

  has 'closes_in';
  has closes_at => (is => 'rw');
  has log       => (is => 'rw');

  sub start ($self) {
    $self->closes_at(Sentry::Internal::Clock::monotonic() + $self->closes_in)
      if defined $self->closes_in;
    print { $self->log } "started\n";
    return;
  }

  sub close_idle ($self) {
    my $now = Sentry::Internal::Clock::monotonic();
    my $due = defined $self->closes_at && $self->closes_at <= $now;
    printf { $self->log } "%s %.3f\n", $due ? 'closed' : 'checked',
      $now - ($self->closes_at // $now);
    $self->closes_at(undef) if $due;
    return;
  }
}

# A socket for a sender in this process: [the worker's end, the sender's]
sub sockets () {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  return ($worker, $sender);
}

# A sender serving $socket, which fails the test rather than waiting for
# good
sub serve ($main) {
  local $SIG{ALRM} = sub { die "The sender kept waiting\n" };
  local $SIG{PIPE} = 'IGNORE';
  alarm 10;
  $main->serve;
  alarm 0;
  return;
}

# What the sender told, once it is done
sub told ($worker, $sender) {
  close $sender;
  my $told = do { local $/; <$worker> };
  return [take_frames(\$told)];
}

# What a sender process sending with $delivery did until its worker was
# gone $seconds after it started: one line per check of the connection, as
# 'closed' or 'checked' and the seconds past it being due
sub kept_connection ($delivery, $seconds) {
  my ($worker, $sender) = sockets();
  pipe my $reader, my $writer or die "pipe: $!";
  $writer->autoflush;
  $delivery->log($writer);

  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $worker;
    close $reader;
    $delivery->start;
    Sentry::Internal::Transport::SenderProcess::Main->new(
      worker_socket => $sender,
      delivery      => $delivery
    )->serve;
    POSIX::_exit(0);
  }
  close $sender;
  close $writer;
  <$reader>;    # started
  Time::HiRes::sleep($seconds);
  close $worker;
  my @checks = map { chomp; [split / /] } <$reader>;
  waitpid $pid, 0;
  return \@checks;
}

subtest 'closes an unused connection when it is due' => sub {
  my $checks
    = kept_connection(Local::KeptConnection->new(closes_in => 0.2), 0.6);

  my @closed = grep { $_->[0] eq 'closed' } @$checks;

  # select may wake a little early: one more check then, not a spin
  is_deeply [scalar @closed, @$checks < 5], [1, 1];
  cmp_ok $closed[0][1], '<', 0.3, 'not much later';
};

# Not waking up now and then, nor spinning
subtest 'waits for envelopes for good without a kept connection' => sub {
  is_deeply kept_connection(Local::KeptConnection->new, 0.3), [];
};

# Records the item types and payloads of what it is to send. Once it sent
# what $then is given (an envelope's first item type, or 'report'), it
# runs $then's code, e.g. ending the worker or letting time pass.
package Local::RecordingProtocol {
  use Sentry::Internal::Base -base;
  use Sentry::Internal::JSON qw(decode_json);

  has sent => (is => 'lazy', default => sub { [] });
  has then => (is => 'lazy', default => sub { {} });

  sub send ($self, $envelope, @) {
    push $self->sent->@*, [
      $envelope->headers,
      map {
        [$_->type, ref $_->payload ? $_->payload : decode_json($_->payload)]
      } $envelope->items->@*
    ];
    $self->_then($envelope->items->[0]->type);
    return;
  }

  sub send_client_report ($self, @) { $self->_then('report'); return }
  sub throttled_until    ($self)    { return 0 }

  sub _then ($self, $what) {
    my $then = delete $self->then->{$what} or return;
    $then->();
    return;
  }
}

# Counts its disconnects; keeps no connection to close when idle. While
# the sender waits for messages, $wait runs, e.g. letting time pass.
package Local::IdleDelivery {
  use Sentry::Internal::Base -base;

  has disconnects => (default => 0);
  has wait => (
    is      => 'lazy',
    default => sub {
      sub { }
    }
  );

  sub disconnect ($self) { $self->{disconnects}++; return }
  sub close_idle ($self) {return}

  sub closes_at ($self) {
    $self->wait->();
    return undef;
  }
}

use constant SESSIONS_HEADERS =>
  { dsn => 'https://key@sentry.example/1', sdk => { name => 'test' } };

# An envelope as the worker hands it over, of the counts of request sessions
# and maybe other items
sub sessions_envelope ($counts, @items) {
  my $envelope = Sentry::Envelope->new(headers => SESSIONS_HEADERS);
  $envelope->add_item(Sentry::Envelope::Item->new(
    type    => 'sessions',
    payload => {
      attrs      => { release => 'app@1.0' },
      aggregates => [{ started => '2026-12-06T10:00:00.000Z', $counts->%* }],
    }
  ));
  $envelope->add_item($_) for @items;
  return $envelope->serialize;
}

sub sessions_sent ($counts) {
  return [
    SESSIONS_HEADERS,
    [
      sessions => {
        attrs      => { release => 'app@1.0' },
        aggregates =>
          [{ started => '2026-12-06T10:00:00.000Z', $counts->%* }],
      }
    ]
  ];
}

sub write_frames ($worker, @frames) {
  my $bytes = join '', @frames;
  syswrite($worker, $bytes) == length $bytes or die "syswrite: $!";
  return;
}

# Past shutdown_timeout, after the worker is gone: nothing may be sent,
# and a client report could not be sent either
subtest 'tells how many envelopes it dropped past shutdown_timeout' => sub {
  my ($worker, $sender) = sockets();
  my $protocol = Local::RecordingProtocol->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    worker_socket => $sender,
    protocol      => $protocol,
  );
  write_frames($worker, (frame(ENVELOPE, '{}')) x 2);
  shutdown $worker, 1;

  my $stderr = stderr_of { serve($main) };

  is_deeply [$protocol->sent, told($worker, $sender), $stderr],
    [
      [],
      [[DONE, 1], [DONE, 2]],
      "[Sentry::Transport::SenderProcess::Main] WARNING: Dropping 2 envelopes:"
      . " shutdown_timeout passed\n"
    ];
};

# https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation
subtest 'counts the sessions of its worker and sends them every minute' => sub {
  my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
  my ($worker, $sender) = sockets();

  # Sending the check-in takes a minute (an event would go first); once the
  # counts are sent, the worker is gone
  my $protocol = Local::RecordingProtocol->new(
    then => {
      check_in => sub { $clock->advance(60) },
      sessions => sub { shutdown $worker, 1 },
    }
  );
  my $main = Sentry::Internal::Transport::SenderProcess::Main->new(
    worker_socket => $sender,
    protocol      => $protocol,
  );
  write_frames(
    $worker,
    frame(ENVELOPE, sessions_envelope({ exited => 2 })),
    frame(
      ENVELOPE,
      sessions_envelope(
        { exited => 1, errored => 1 },
        Sentry::Envelope::Item->new(
          type    => 'check_in',
          payload => { a => 1 }
        )
      )
    )
  );

  serve($main);
  $clock->unfreeze;

  is_deeply [$protocol->sent, told($worker, $sender)],
    [
      [
        [SESSIONS_HEADERS, ['check_in', { a => 1 }]],
        sessions_sent({ exited => 3, errored => 1 }),
      ],
      [[DONE, 1], [DONE, 2]],
    ];
};

# The session flusher must be flushed before the transport closes
subtest 'sends the sessions it counts at a flush and when it ends' => sub {
  my @sent;
  for my $end ('flush', 'socket') {
    my ($worker, $sender) = sockets();
    my $protocol
      = Local::RecordingProtocol->new($end eq 'flush'
        ? (then => { report => sub { shutdown $worker, 1 } })
        : ());
    my $main = Sentry::Internal::Transport::SenderProcess::Main->new(
      worker_socket    => $sender,
      protocol         => $protocol,
      shutdown_timeout => 5,
    );
    write_frames(
      $worker,
      frame(ENVELOPE, sessions_envelope({ crashed => 1 })),
      $end eq 'flush' ? frame(FLUSH, 1) : ()
    );
    shutdown $worker, 1 if $end eq 'socket';
    serve($main);
    push @sent, $protocol->sent;
  }

  is_deeply \@sent,
    [[sessions_sent({ crashed => 1 })], [sessions_sent({ crashed => 1 })]];
};

# The next counts are a minute away: a connection kept for them would only
# idle
subtest 'sends the counts once due while it waits, keeping no connection' =>
  sub {
    my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
    my ($worker, $sender) = sockets();
    my $protocol = Local::RecordingProtocol->new(
      then => { sessions => sub { shutdown $worker, 1 } });

    # A minute passes whenever it waits
    my $delivery
    = Local::IdleDelivery->new(wait => sub { $clock->advance(60) });
    my $main = Sentry::Internal::Transport::SenderProcess::Main->new(
      worker_socket    => $sender,
      protocol         => $protocol,
      delivery         => $delivery,
      shutdown_timeout => 5,
    );
    write_frames($worker, frame(SESSIONS, sessions_envelope({ exited => 2 })));

    serve($main);
    $clock->unfreeze;

    is_deeply [$protocol->sent, $delivery->disconnects],
    [[sessions_sent({ exited => 2 })], 1];
  };

subtest 'drops the counts past shutdown_timeout, with a warning' => sub {
  my ($worker, $sender) = sockets();
  my $protocol = Local::RecordingProtocol->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    worker_socket => $sender,
    protocol      => $protocol,
  );
  write_frames($worker, frame(SESSIONS, sessions_envelope({ exited => 1 })));
  shutdown $worker, 1;

  my $stderr = stderr_of { serve($main) };

  is_deeply [$protocol->sent, [$stderr =~ /(Dropping session counts)/g]],
    [[], ['Dropping session counts']];
};

# Between the attempts of a request (see
# Sentry::Internal::Transport::Delivery::HttpTiny's on_pause): [whether it
# paused at least $least and less than $most seconds, the deadline it
# returned, and whether it has passed, what it told of the event the
# worker handed over meanwhile] after the worker sent it and ended
sub paused ($seconds, $shutdown_timeout, $least, $most) {
  my ($worker, $sender) = sockets();
  my $protocol = Local::RecordingProtocol->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    worker_socket    => $sender,
    protocol         => $protocol,
    shutdown_timeout => $shutdown_timeout,
  );
  write_frames(
    $worker,
    frame(
      ENVELOPE,
      Sentry::Envelope->new->add_item(
        Sentry::Envelope::Item->new(type => 'event', payload => { a => 1 })
      )->serialize
    )
  );
  shutdown $worker, 1;
  my $started = Time::HiRes::time;
  my $until   = $main->pause($seconds);
  my $paused  = Time::HiRes::time - $started;
  my $passed  = $until && $until->has_passed;
  stderr_of { serve($main) };
  return [
    $paused >= $least && $paused < $most,
    defined $until,
    $passed, told($worker, $sender),
  ];
}

subtest 'reads from its worker while it pauses, ending by shutdown_timeout '
  . 'once the worker is gone' => sub {
    is_deeply paused(0.2, 5, 0.2, 1), [!!1, !!1, !!0, [[DONE, 1]]];
  };

# Sleeping until shutdown_timeout would leave no time for the sessions and
# the client report
subtest 'gives up at once on a retry shutdown_timeout leaves no time for' =>
  sub {
    is_deeply paused(2, 0.5, 0, 0.2), [!!1, !!1, !!1, [[DONE, 1]]];
  };

# client-reports.mdx, processing failures
subtest 'counts an envelope lost whose sending dies in the SDK' => sub {
  my ($worker, $sender) = sockets();
  my $protocol = Sentry::Internal::Transport::Protocol->from_config({
    dsn                         => 'http://key@127.0.0.1:9/1',
    http_timeout                => 1,
    transport_compression_level => 0,
    send_client_reports         => 1,
    sentry_client               => 'sentry.perl/test',
  });
  my $main = Sentry::Internal::Transport::SenderProcess::Main->new(
    worker_socket => $sender,
    protocol      => $protocol
  );

  write_frames(
    $worker,
    frame(
      ENVELOPE,
      Sentry::Envelope->new->add_item(
        Sentry::Envelope::Item->new(type => 'event', payload => {})
      )->serialize
    )
  );

  # Making the request dies; the worker is gone then: nothing is left to
  # send
  no warnings 'redefine';
  local *Sentry::Envelope::serialize
    = sub (@) { shutdown $worker, 1; die "broken\n" };
  use warnings;
  my $stderr = stderr_of { serve($main) };

  is_deeply [
    !!($stderr =~ /failed in the SDK: broken/),
    $protocol->client_reports->discarded_events
    ],
    [
      !!1,
      [{ reason => 'internal_sdk_error', category => 'error', quantity => 1 }]
    ];
};

done_testing;
