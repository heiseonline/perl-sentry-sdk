use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use IO::Select;
use Local::HttpServer;
use Local::Wait qw(wait_until);
use POSIX       ();
use Sentry::Envelope;
use Sentry::Runtime qw(FASTCGI MOD_PERL MOJO PSGI);
use Sentry::SDK;
use Sentry::Transport::SenderProcess;
use Time::HiRes;

# Sentry answering each envelope after a second
sub slow_sentry ($envelopes) {
  return Local::HttpServer->start((Local::HttpServer->slow_ok(1)) x $envelopes);
}

sub dsn ($sentry) {
  return 'http://key@127.0.0.1:' . $sentry->port . '/1';
}

sub sent ($sentry) {
  return [map { /"message":"([^"]+)"/ ? $1 : /"type":"(\w+)"/ ? $1 : '?' }
      $sentry->requests->@*];
}

sub timed ($cb) {
  my $start  = Time::HiRes::time;
  my @result = $cb->();
  return (Time::HiRes::time - $start, @result);
}

sub sender () {
  return Sentry::SDK->get_client->transport->_sender_process;
}

sub discarded () {
  return Sentry::SDK->get_client->transport->client_reports->discarded_events;
}

# The pid of the sender, once it told it is ready
sub started ($sender) {
  return wait_until(sub { $sender->_poll; $sender->_child }, 5)
    || die "The sender did not start\n";
}

# Kills the sender and waits until the socket tells it ended, as the
# transport finds out next. It tells nothing else meanwhile.
sub kill_sender ($sender) {
  kill 'KILL', $sender->_child;
  IO::Select->new($sender->_socket)->can_read(5)
    or die "The killed sender's socket stays open\n";
  return;
}

describe 'Sentry::Transport::SenderProcess' => sub {
  before each => sub {
    Sentry::Transport::SenderProcess->reset_all;
    Sentry::Transport::State->reset_all;
    Sentry::Runtime->reset;
  };

  after each => sub {
    Sentry::Transport::SenderProcess->reset_all;
    Sentry::Runtime->reset;
    Sentry::SDK->init({});
  };

  describe 'in a process serving requests' => sub {
    before each => sub {
      Sentry::Runtime->serves_requests(FASTCGI);
    };

    it 'hands events over without waiting, and flush waits for them' => sub {
      my $sentry = slow_sentry(2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });

      my ($capturing) = timed(sub {
        Sentry::SDK->capture_message($_) for qw(one two);
      });
      my ($flushing, $flushed) = timed(sub { Sentry::SDK->flush(5) });

      is_deeply [
        $capturing < 0.5, $flushing > 1,
        $flushed,         sender()->failed,
        sent($sentry)
        ],
        [1, 1, 1, undef, [qw(one two)]];
    };

    it 'names itself after its worker, whose name stays' => sub {
      my $sentry = slow_sentry(1);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      local $0 = 'my worker';
      Sentry::SDK->capture_message('named');
      Sentry::SDK->flush(5);
      my %names
        = ($$ => 'my worker', sender()->_child => "sentry sender of $$");

      # Only whether: some systems show the environment after the name.
      # Unrecorded, the breadcrumb would end up in the events of later tests.
      is_deeply [
        map { index(CORE::readpipe("ps -o command= -p $_"), $names{$_}) == 0 }
        sort keys %names
        ],
        [!!1, !!1];
    };

    it 'tells when flush runs out of time' => sub {
      my $sentry = slow_sentry(1);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });

      Sentry::SDK->capture_message('slow');
      my ($flushing, $flushed) = timed(sub { Sentry::SDK->flush(0.3) });

      is_deeply [$flushed, $flushing < 0.8, sent($sentry)],
        [!!0, !!1, ['slow']];
    };

    it 'starts a sender of its own in a forked child' => sub {
      my $sentry = slow_sentry(2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      Sentry::SDK->capture_message('parent');
      Sentry::SDK->flush(5);
      my $parents = sender()->_child;

      pipe my $reader, my $writer or die "pipe: $!";
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        close $reader;

        # As a prefork server's worker does when it serves a request
        Sentry::Runtime->serves_requests(FASTCGI);
        Sentry::SDK->capture_message('child');
        Sentry::SDK->flush(5);
        print {$writer} sender()->_child;
        close $writer;
        POSIX::_exit(0);
      }
      close $writer;
      my $childs = <$reader>;
      waitpid $pid, 0;

      is_deeply [$childs ne $parents, sent($sentry)], [1, [qw(parent child)]];
    };

    it 'drops envelopes beyond transport_queue_size' => sub {
      my $sentry = slow_sentry(1);
      Sentry::SDK->init({
        dsn                  => dsn($sentry),
        transport_queue_size => 1,
        send_client_reports  => 0,
      });

      my $stderr = capture_stderr {
        Sentry::SDK->capture_message($_) for qw(sent dropped dropped);
      };
      Sentry::SDK->flush(5);

      is_deeply [discarded(), sent($sentry), $stderr =~ /busy, dropping/],
        [
          [{ reason => 'queue_overflow', category => 'error', quantity => 2 }],
          ['sent'], 1
        ];
    };

    it
      'counts what a killed sender got as lost, and sends itself until another may start'
      => sub {
        # The server still answers the killed sender for a second: the timeout
        # leaves room for that, so that "after" is not lost to it on a slow host
        my $sentry = Local::HttpServer->start(Local::HttpServer->slow_ok(1),
          "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        Sentry::SDK->init({
          dsn => dsn($sentry), send_client_reports => 0, http_timeout => 10, });

        Sentry::SDK->capture_message('in flight');
        my $sender = sender();
        started($sender);
        $sentry->wait_for_request or die "Sentry got no request\n";
        kill_sender($sender);

        capture_stderr {
          Sentry::SDK->capture_message('after');
          Sentry::SDK->flush(5);
        };

        # No new sender within 30 seconds of the last
        is_deeply [discarded(), sent($sentry)->[-1], $sender->is_running],
        [
          [{
            reason   => 'internal_sdk_error',
            category => 'error',
            quantity => 1
          }],
          'after',
          !!0
        ];
      };

    # A sender that reads nothing: what the socket's buffers do not take
    # stays unwritten
    my $stopped_sender = sub ($sentry, %options) {
      Sentry::SDK->init({
        dsn                         => dsn($sentry),
        send_client_reports         => 0,
        transport_compression_level => 0,
        %options,
      });
      my $transport = Sentry::SDK->get_client->transport;
      my $sender    = $transport->_sender_process(1);
      $transport->send_envelope(Sentry::Envelope->new);
      wait_until(
        sub {
          $sender->_poll;
          $sender->_child && !$sender->_inflight->@*;
        },
        5
      );
      kill 'STOP', $sender->_child;
      return ($transport, $sender);
    };
    my $event = sub ($message, $size = 0) {
      return Sentry::Envelope->new->add_item(Sentry::Envelope::Item->new(
        type    => 'event',
        payload => { message => $message, extra => { x => 'x' x $size } }
      ));
    };

    # E.g. at exit, when Sentry is slow
    it 'sends events before transactions it got meanwhile' => sub {
      my $sentry = slow_sentry(4);
      my ($transport, $sender) = $stopped_sender->($sentry);

      my $transaction = Sentry::Envelope->new->add_item(
        Sentry::Envelope::Item->new(type => 'transaction'));
      $transport->send_envelope($_)
        for $transaction, $event->('first'), $transaction, $event->('second');
      kill 'CONT', $sender->_child;
      my $flushed = Sentry::SDK->flush(10);

      is_deeply [$flushed, $sender->_inflight, sent($sentry)],
        [1, [], [qw(first second transaction transaction)]];
    };

    my $ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";

    it 'is unhealthy while its queue is full' => sub {
      my $sentry = Local::HttpServer->start(($ok) x 2);
      my ($transport, $sender)
        = $stopped_sender->($sentry, transport_queue_size => 2);

      my @healthy = $transport->is_healthy;
      $transport->send_envelope($event->('queued'));
      push @healthy, $transport->is_healthy;
      $transport->send_envelope($event->('full'));
      push @healthy, $transport->is_healthy;
      kill 'CONT', $sender->_child;
      Sentry::SDK->flush(5);

      is_deeply [@healthy, $transport->is_healthy, sent($sentry)],
        [!!1, !!1, !!0, !!1, [qw(queued full)]];
    };

    it 'is unhealthy while its socket takes no more' => sub {
      my $sentry = Local::HttpServer->start($ok);
      my ($transport, $sender) = $stopped_sender->($sentry);

      $transport->send_envelope($event->('unwritten', 2**24));
      my $healthy = $transport->is_healthy;
      kill 'CONT', $sender->_child;
      Sentry::SDK->flush(5);

      is_deeply [$healthy, $transport->is_healthy, sent($sentry)],
        [!!0, !!1, ['unwritten']];
    };

    it 'is unhealthy while its sender says Sentry rate-limits' => sub {
      my $sentry
        = Local::HttpServer->start(
            "HTTP/1.1 200 OK\r\nX-Sentry-Rate-Limits: 60:span:organization\r\n"
          . "Content-Length: 0\r\n\r\n");
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      my $transport = Sentry::SDK->get_client->transport;

      Sentry::SDK->capture_message('limited');
      Sentry::SDK->flush(5);
      my $now = Time::HiRes::time;

      is_deeply [
        $transport->is_healthy($now), $transport->is_healthy($now + 61),
        sent($sentry)
        ],
        [!!0, !!1, ['limited']];
    };

    # Its state is a new one's: it tells once it is throttled itself
    it 'forgets what a previous sender told about throttling' => sub {
      my $sentry = Local::HttpServer->start(($ok) x 2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      my $transport = Sentry::SDK->get_client->transport;
      Sentry::SDK->capture_message('first');
      Sentry::SDK->flush(5);
      sender()->_throttled_until(Time::HiRes::time + 60);
      my $throttled = $transport->is_healthy;

      $transport->disconnect;
      Sentry::SDK->capture_message('second');
      Sentry::SDK->flush(5);

      is_deeply [$throttled, $transport->is_healthy, sent($sentry)],
        [!!0, !!1, [qw(first second)]];
    };

    it 'sends itself what a killed sender did not get' => sub {
      my $sentry = slow_sentry(1);
      my ($transport, $sender) = $stopped_sender->($sentry);

      $transport->send_envelope($event->('written'));
      $transport->send_envelope($event->('unwritten', 2**24));
      kill_sender($sender);
      capture_stderr { Sentry::SDK->flush(5) };

      is_deeply [discarded(), sent($sentry)],
        [
          [{
            reason   => 'internal_sdk_error',
            category => 'error',
            quantity => 1
          }],
          ['unwritten']
        ];
    };

    # There may be no next event for long
    it 'sends what a killed sender did not get when a request ends' => sub {
      my $sentry = slow_sentry(1);
      my ($transport, $sender) = $stopped_sender->($sentry);

      $transport->send_envelope($event->('unwritten', 2**24));
      kill_sender($sender);
      capture_stderr { Sentry::Transport::SenderProcess->pump_all };

      is_deeply sent($sentry), ['unwritten'];
    };

    # The sender outlives the transport that started it, e.g. after init
    # with the same options: the next one's envelopes must not wait
    it 'sends what a killed sender did not get after its transport is gone' =>
      sub {
        my $sentry = slow_sentry(1);
        my (undef, $sender) = $stopped_sender->($sentry);
        Sentry::SDK->init({
          dsn                         => dsn($sentry),
          send_client_reports         => 0,
          transport_compression_level => 0,
        });
        my $transport = Sentry::SDK->get_client->transport;

        $transport->send_envelope($event->('unwritten', 2**24));
        kill_sender($sender);
        capture_stderr { Sentry::Transport::SenderProcess->pump_all };

        is_deeply [$transport->_sender_process == $sender, sent($sentry)],
        [!!1, ['unwritten']];
      };

    it 'sends itself what a disconnected sender did not get' => sub {
      my $sentry = slow_sentry(1);
      my ($transport, $sender) = $stopped_sender->($sentry);
      my $child = $sender->_child;

      $transport->send_envelope($event->('unwritten', 2**24));
      $transport->disconnect;
      kill 'KILL', $child;

      is_deeply [discarded(), sent($sentry)], [[], ['unwritten']];
    };

    # E.g. before a preforking server forks its workers
    it 'sends what it got when disconnected, then starts anew' => sub {
      my $sentry = slow_sentry(2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });

      Sentry::SDK->capture_message('before');
      my $first = sender();
      wait_until(
        sub {
          $first->_poll;
          !$first->_inflight->@* && $first->_child || !$first->_socket;
        },
        5
      );
      Sentry::SDK->get_client->transport->disconnect;
      Sentry::SDK->capture_message('after');
      Sentry::SDK->flush(5);

      is_deeply [discarded(), sent($sentry)], [[], [qw(before after)]];
    };

    it 'sends without a sender that cannot start' => sub {
      my $sentry = Local::HttpServer->start(
        ("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") x 2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });

      no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      local *Sentry::Transport::SenderProcess::_perl
        = sub () {'/nonexistent/perl'};
      my $stderr = capture_stderr {
        Sentry::SDK->capture_message($_) for qw(first second);
        Sentry::SDK->flush(5);
      };

      is_deeply [sent($sentry), [$stderr =~ /(could not start)/]],
        [[qw(first second)], ['could not start']];
    };

    it 'is not used with background_sender off' => sub {
      Sentry::SDK->init({
        dsn => 'http://key@127.0.0.1:9/1', background_sender => 0 });
      is sender(), undef;
    };
  };

  # Many workers (mod_perl), or a loop sending in the background already
  it 'is used under mod_perl and Mojo::IOLoop with background_sender on' =>
    sub {
      my %used;
      for my $server (MOD_PERL, MOJO, PSGI) {
        Sentry::Runtime->serves_requests($server);
        for my $on (undef, 1) {
          Sentry::SDK->init({
            dsn => 'http://key@127.0.0.1:9/1', background_sender => $on, });
          my $transport = Sentry::SDK->get_client->transport;
          $used{$server}{ $on // 'default' } = !!$transport->_sender_process(1);
          Sentry::Transport::SenderProcess->reset_all;
        }
      }

      is_deeply \%used,
      {
        mod_perl => { default => !!0, 1 => !!1 },
        mojo     => { default => !!0, 1 => !!1 },
        psgi     => { default => !!1, 1 => !!1 },
      };
    };

  it 'is not used by short processes (CGI, scripts)' => sub {
    Sentry::SDK->init({ dsn => 'http://key@127.0.0.1:9/1' });
    is sender(), undef;
  };

  # A worker capturing an event and exiting, with $shutdown_timeout; returns
  # its exit status and how long it took
  my $exit = sub ($sentry, $shutdown_timeout) {
    return timed(sub {
      system $^X, (map {"-I$_"} grep { !ref } @INC), '-e',
        <<~'PERL', dsn($sentry), $shutdown_timeout;
        use Sentry::Runtime;
        use Sentry::SDK;
        Sentry::Runtime->serves_requests(Sentry::Runtime::FASTCGI);
        Sentry::SDK->init({
          dsn => $ARGV[0], shutdown_timeout => $ARGV[1],
          send_client_reports => 0, http_timeout => 4,
        });
        Sentry::SDK->capture_message('at exit');
        exit 3;
        PERL
      return $? >> 8;
    });
  };

  # A worker serving requests running $code with perl's @switches;
  # returns how long it took and what it printed
  my $worker = sub ($switches, $code, @args) {
    return timed(sub {
      open my $output, '-|', $^X, $switches->@*,
        (map {"-I$_"} grep { !ref } @INC), '-e', <<~"PERL", @args
        use Sentry::Runtime;
        use Sentry::SDK;
        Sentry::Runtime->serves_requests(Sentry::Runtime::FASTCGI);
        $code
        PERL
        or die "Cannot run perl: $!";
      local $/;
      return scalar <$output>;
    });
  };
  my $sending = <<~'PERL';
    Sentry::SDK->init({ dsn => $ARGV[0], send_client_reports => 0 });
    Sentry::SDK->capture_message('worker');
    Sentry::SDK->flush(5);
    my $sender = Sentry::SDK->get_client->transport->_sender_process;
    print $sender->failed // ($sender->_child ? 'sender' : 'none');
    PERL

  it 'works under taint mode' => sub {
    my $sentry = slow_sentry(1);
    my (undef, $output)
      = $worker->(['-T'], <<~"PERL", dsn($sentry), '/nowhere');
      # E.g. use lib "\$FindBin::Bin/lib"
      BEGIN { push \@INC, \$ARGV[1] }
      $sending
      PERL

    is_deeply [$output, sent($sentry)], ['sender', ['worker']];
  };

  # E.g. daemons that do not reap their children
  it 'starts with CHLD ignored while other children run' => sub {
    my $sentry = slow_sentry(1);
    my ($seconds, $output) = $worker->([], <<~"PERL", dsn($sentry));
      \$SIG{CHLD} = 'IGNORE';
      POSIX::_exit(0) if !fork;    # a job
      if (!fork) { close STDOUT; exec 'sleep', 8 }
      $sending
      PERL

    # Waiting for the other child would take 8 seconds
    is_deeply [$output, $seconds < 6, sent($sentry)],
      ['sender', 1, ['worker']];
  };

  it 'is waited for at exit, which keeps the exit status' => sub {
    my $sentry = slow_sentry(1);
    my ($seconds, $status) = $exit->($sentry, 2);

    is_deeply [$status, $seconds > 1, sent($sentry)], [3, 1, ['at exit']];
  };

  it 'delays the exit at most by shutdown_timeout' => sub {
    my $sentry = Local::HttpServer->start(undef);    # never answers
    my ($seconds, $status);
    my $stderr
      = capture_stderr { ($seconds, $status) = $exit->($sentry, 0.5) };
    $sentry->stop;

    is_deeply [
      $status, $seconds < 3,    # http_timeout: 4 seconds
      $stderr =~ /(Not all events were sent)/
      ],
      [3, 1, 'Not all events were sent'];
  };
};

runtests;
