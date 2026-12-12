use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(stderr_of);
use IO::Handle;
use POSIX                      ();
use Sentry::Internal::Clock    ();
use Sentry::Internal::Deadline ();
use Sentry::Envelope           ();
use Sentry::Envelope::Item     ();
use Sentry::Test::Clock        ();
use Sentry::Internal::Transport::SenderProcess::Frame
  qw(DONE ENVELOPE FLUSH FLUSHED SESSIONS frame take_frames);
use Sentry::Internal::Transport::Protocol;
use Sentry::Internal::Transport::SenderProcess::Main;
use Socket qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Test::More;
use Time::HiRes;

# A delivery whose connection is due to be closed $closes_in seconds after
# the sender started serving: tells $log of each check, and when one closed
package Local::KeptConnection {
  use Sentry::Internal::Base -base;

  has closes_in => undef;
  has closes_at => undef;
  has log       => undef;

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

# What a sender process sending with $delivery did until its worker was
# gone $seconds after it started: one line per check of the connection, as
# 'closed' or 'checked' and the seconds past it being due
sub serve ($delivery, $seconds) {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  pipe my $reader, my $writer or die "pipe: $!";
  $writer->autoflush;
  $delivery->log($writer);

  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $worker;
    close $reader;
    $delivery->start;
    Sentry::Internal::Transport::SenderProcess::Main->new(
      _socket   => $sender,
      _delivery => $delivery
    )->_serve;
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
  my $checks = serve(Local::KeptConnection->new(closes_in => 0.2), 0.6);

  my @closed = grep { $_->[0] eq 'closed' } @$checks;

  # select may wake a little early: one more check then, not a spin
  is_deeply [scalar @closed, @$checks < 5], [1, 1];
  cmp_ok $closed[0][1], '<', 0.3, 'not much later';
};

# Not waking up now and then, nor spinning
subtest 'waits for envelopes for good without a kept connection' => sub {
  is_deeply serve(Local::KeptConnection->new, 0.3), [];
};

# Past shutdown_timeout, after the worker is gone: nothing may be sent,
# and a client report could not be sent either
package Local::LateProtocol {
  use Sentry::Internal::Base -base;

  has sent => sub { [] };

  sub send ($self, @args)           { push $self->sent->@*, 'envelope'; return }
  sub send_client_report ($self, @) { push $self->sent->@*, 'report'; return }
  sub throttled_until    ($self)    { return 0 }
}

subtest 'tells how many envelopes it dropped past shutdown_timeout' => sub {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $protocol = Local::LateProtocol->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket       => $sender,
    _protocol     => $protocol,
    _socket_ended => Sentry::Internal::Deadline->after(0),
    _queue        =>
      [map { { type => ENVELOPE, payload => '{}', number => $_ } } 1 .. 2],
  );

  my $stderr = stderr_of { $main->_serve };
  close $sender;
  my $told = do { local $/; <$worker> };

  is_deeply [$protocol->sent, [take_frames(\$told)], $stderr],
    [
      [],
      [[DONE, 1], [DONE, 2]],
      "[Sentry::Transport::SenderProcess::Main] WARNING: Dropping 2 envelopes:"
      . " shutdown_timeout passed\n"
    ];
};

# Records the item types and payloads of what it is to send
package Local::RecordingProtocol {
  use Sentry::Internal::Base -base;
  use Sentry::Internal::JSON qw(decode_json);

  has sent => sub { [] };

  sub send ($self, $envelope, @) {
    push $self->sent->@*, [
      $envelope->headers,
      map {
        [$_->type, ref $_->payload ? $_->payload : decode_json($_->payload)]
      } $envelope->items->@*
    ];
    return;
  }
  sub send_client_report ($self, @) {return}
  sub throttled_until    ($self)    { return 0 }
}

# An envelope as the worker hands it over, of the counts of request sessions
# and maybe other items
sub sessions_envelope ($number, $counts, @items) {
  my $envelope = Sentry::Envelope->new(headers =>
      { dsn => 'https://key@sentry.example/1', sdk => { name => 'test' } });
  $envelope->add_item(Sentry::Envelope::Item->new(
    type    => 'sessions',
    payload => {
      attrs      => { release => 'app@1.0' },
      aggregates => [{ started => '2026-12-06T10:00:00.000Z', $counts->%* }],
    }
  ));
  $envelope->add_item($_) for @items;
  return {
    type    => ENVELOPE,
    payload => $envelope->serialize,
    number  => $number
  };
}

use constant SESSIONS_HEADERS =>
  { dsn => 'https://key@sentry.example/1', sdk => { name => 'test' } };

# https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation
subtest 'counts the sessions of its worker and sends them every minute' => sub {
  my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $protocol = Local::RecordingProtocol->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket   => $sender,
    _protocol => $protocol,
  );
  $main->_handle(sessions_envelope(1, { exited => 2 }));
  $clock->advance(20);
  $main->_handle(sessions_envelope(
    2,
    { exited => 1, errored => 1 },
    Sentry::Envelope::Item->new(type => 'event', payload => { a => 1 })
  ));
  my @before = ($protocol->sent->@*);
  my $wait   = $main->_wait;
  $clock->advance(40);
  my $due = $main->_sessions_are_due;
  $main->_send_sessions;
  my $wait_after = $main->_wait;
  $clock->unfreeze;
  close $sender;
  my $told = do { local $/; <$worker> };

  is_deeply [
    \@before,        $wait,       $due,
    $protocol->sent, $wait_after, [take_frames(\$told)]
    ],
    [
      [[SESSIONS_HEADERS, ['event', { a => 1 }]]],
      40,
      !!1,
      [
        [SESSIONS_HEADERS, ['event', { a => 1 }]],
        [
          SESSIONS_HEADERS,
          [
            sessions => {
              attrs      => { release => 'app@1.0' },
              aggregates => [{
                started => '2026-12-06T10:00:00.000Z',
                exited  => 3,
                errored => 1
              }],
            }
          ]
        ]
      ],
      undef,
      [[DONE, 1], [DONE, 2]],
    ];
};

# The session flusher must be flushed before the transport closes
subtest 'sends the sessions it counts at a flush and when it ends' => sub {
  my @sent;
  for my $end ('flush', 'socket') {
    socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
      or die "socketpair: $!";
    my $protocol = Local::RecordingProtocol->new;
    my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
      _socket   => $sender,
      _protocol => $protocol,
      _shutdown => 5,
      _queue    => [
        sessions_envelope(1, { crashed => 1 }),
        $end eq 'flush' ? { type => FLUSH, payload => 1 } : (),
      ],
    );
    $end eq 'flush'
      ? do { $main->_handle(shift $main->_queue->@*) for 1 .. 2 }
      : do { local $SIG{PIPE} = 'IGNORE'; close $worker; $main->_serve };
    push @sent, $protocol->sent;
  }

  my $sessions = [
    SESSIONS_HEADERS,
    [
      sessions => {
        attrs      => { release => 'app@1.0' },
        aggregates =>
          [{ started => '2026-12-06T10:00:00.000Z', crashed => 1 }],
      }
    ]
  ];
  is_deeply \@sent, [[$sessions], [$sessions]];
};

# Records whether the worker was gone by each send, and lets it go
package Local::ClosingProtocol {
  use Sentry::Internal::Base 'Local::RecordingProtocol';

  has main   => undef;
  has worker => undef;
  has gone   => sub { [] };

  sub send ($self, @args) {
    push $self->gone->@*, !!$self->main->_until;
    close $self->worker;
    return $self->SUPER::send(@args);
  }
}

# Counts its disconnects; keeps no connection to close when idle
package Local::DisconnectingDelivery {
  use Sentry::Internal::Base -base;

  has disconnects => 0;

  sub disconnect ($self) { $self->{disconnects}++; return }
  sub closes_at  ($self) { return undef }
  sub close_idle ($self) {return}
}

subtest 'sends the counts once due while it waits for messages' => sub {
  my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $protocol = Local::ClosingProtocol->new(worker => $worker);
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket         => $sender,
    _protocol       => $protocol,
    _shutdown       =>  5,
    _sessions_since => -60,
  );
  $protocol->main($main);
  syswrite $worker,
    frame(SESSIONS,
      Sentry::Envelope->parse(sessions_envelope(1, { exited => 2 })->{payload})
      ->serialize);
  {
    local $SIG{PIPE} = 'IGNORE';
    $main->_serve;
  }
  $clock->unfreeze;

  is_deeply [$protocol->gone, $protocol->sent],
    [
      [!!0],
      [[
        SESSIONS_HEADERS,
        [
          sessions => {
            attrs      => { release => 'app@1.0' },
            aggregates =>
            [{ started => '2026-12-06T10:00:00.000Z', exited => 2 }],
          }
        ]
      ]]
    ];
};

# The next counts are a minute away: a connection kept for them would only
# idle
subtest 'keeps no connection after sending the counts while idle' => sub {
  my $clock = Sentry::Test::Clock->freeze(1_767_225_600);
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $protocol = Local::ClosingProtocol->new(worker => $worker);
  my $delivery = Local::DisconnectingDelivery->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket         => $sender,
    _protocol       => $protocol,
    _delivery       => $delivery,
    _shutdown       =>  5,
    _sessions_since => -60,
  );
  $protocol->main($main);
  $main->_sessions->add_payload({
    attrs      => { release => 'app@1.0' },
    aggregates => [{ started => '2026-12-06T10:00:00.000Z', exited => 1 }],
  });
  {
    local $SIG{PIPE} = 'IGNORE';
    $main->_serve;
  }
  $clock->unfreeze;

  is_deeply [scalar $protocol->sent->@*, $delivery->disconnects], [1, 1];
};

subtest 'drops the counts past shutdown_timeout, with a warning' => sub {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $protocol = Local::RecordingProtocol->new;
  my $main     = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket       => $sender,
    _protocol     => $protocol,
    _socket_ended => Sentry::Internal::Deadline->after(0),
    _queue        => [sessions_envelope(1, { exited => 1 })],
  );
  $main->_sessions->add_payload({
    attrs      => { release => 'app@1.0' },
    aggregates => [{ started => '2026-12-06T10:00:00.000Z', exited => 1 }],
  });
  $main->_sessions_since(-60);
  my $stderr = stderr_of { $main->_serve };

  is_deeply [$protocol->sent, [$stderr =~ /(Dropping session counts)/g]],
    [[], ['Dropping session counts']];
};

# Between the attempts of a request (see Sentry::Internal::Transport::Delivery::HttpTiny's
# on_pause): [whether it paused at least $least and less than $most
# seconds, the deadline it returned, and whether it has passed, the
# envelopes queued meanwhile] after the worker sent an envelope and ended
sub paused ($seconds, $shutdown_timeout, $least, $most) {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $main = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket   => $sender,
    _shutdown => $shutdown_timeout
  );
  syswrite $worker, frame(ENVELOPE, '{}');
  close $worker;
  my $started = Time::HiRes::time;
  my $until   = $main->_pause($seconds);
  my $paused  = Time::HiRes::time - $started;
  return [
    $paused >= $least && $paused < $most,
    defined $until,
    $until && $until->has_passed,
    [map { $_->{number} } $main->_queue->@*]
  ];
}

subtest 'reads from its worker while it pauses, ending by shutdown_timeout '
  . 'once the worker is gone' => sub {
    is_deeply paused(0.2, 5, 0.2, 1), [!!1, !!1, !!0, [1]];
  };

# Sleeping until shutdown_timeout would leave no time for the sessions and
# the client report
subtest 'gives up at once on a retry shutdown_timeout leaves no time for' =>
  sub {
    is_deeply paused(2, 0.5, 0, 0.2), [!!1, !!1, !!1, [1]];
  };

# client-reports.mdx, processing failures
subtest 'counts an envelope lost whose sending dies in the SDK' => sub {
  socketpair my $worker, my $sender, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  my $protocol = Sentry::Internal::Transport::Protocol->from_config({
    dsn                         => 'http://key@127.0.0.1:9/1',
    http_timeout                => 2,
    transport_compression_level => 6,
    send_client_reports         => 1,
  });
  my $main = Sentry::Internal::Transport::SenderProcess::Main->new(
    _socket   => $sender,
    _protocol => $protocol
  );
  my $envelope = Sentry::Envelope->new->add_item(
    Sentry::Envelope::Item->new(type => 'event', payload => {}));
  no warnings 'redefine';
  local *Sentry::Internal::Transport::Protocol::_encode
    = sub (@) { die "broken\n" };
  use warnings;

  my $stderr = stderr_of {
    $main->_handle({
      type => ENVELOPE, payload => $envelope->serialize, number => 1 });
  };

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
