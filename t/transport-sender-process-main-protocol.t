use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use IO::Select  ();
use Local::Mock qw(stub);
use Local::SenderMain;
use Local::Wait qw(wait_for_exit);
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Internal::Event;
use Sentry::Internal::JSON qw(decode_json encode_json);
use Sentry::Internal::Transport::SenderProcess::Frame
  qw(CONFIG DONE ENVELOPE FLUSH FLUSHED READY SESSIONS frame);
use Sentry::Test::Server;
use Socket      qw(SO_RCVBUF SO_SNDBUF SOL_SOCKET);
use Time::HiRes ();

# The sender process as its worker speaks to it: how it reads the frames
# off the socket, and how they agree on the protocol between them, the
# modules on disk being of another SDK version than the worker's

sub config ($sentry, %options) {
  return frame(
    CONFIG,
    encode_json({
      dsn                         => $sentry->dsn,
      sentry_client               => 'sentry.perl/test',
      http_timeout                => 2,
      transport_compression_level => 0,
      send_client_reports         => 0,
      shutdown_timeout            => 2,
      %options,
    })
  );
}

sub event ($message) {
  return frame(
    ENVELOPE,
    Sentry::Envelope->new->add_item(
      Sentry::Internal::Event->from_hash({ message => $message })
        ->to_envelope_item
    )->serialize
  );
}

# The READY it told, read
sub ready ($told) {
  my ($payload) = map { $_->[1] } grep { $_->[0] eq READY } $told->@*;
  return $payload =~ /\A\d+\z/ ? $payload : decode_json($payload);
}

# An envelope of the session counts of a request
sub sessions () {
  return Sentry::Envelope->new->add_item(Sentry::Envelope::Item->new(
    type    => 'sessions',
    payload => {
      attrs      => { release => 'app@1.0' },
      aggregates => [{ started => '2026-12-06T10:00:00.000Z', exited => 1 }],
    }
  ))->serialize;
}

sub messages ($sentry) { [map { $_->{message} } $sentry->events->@*] }

describe 'Sentry::Internal::Transport::SenderProcess::Main' => sub {
  it 'reads frames however the socket splits them' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start;
    $sender->dribble_frames(config($sentry), event('split'), frame(FLUSH, 1));
    my ($told, $logged) = $sender->end;

    is_deeply [$told, messages($sentry), $logged],
      [[[READY, $sender->pid], [DONE, 1], [FLUSHED, 1]], ['split'], ''];
  };

  it 'handles no frame its worker cut off by ending' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start;
    my $cut    = event('cut');
    $sender->write_frames(config($sentry), event('whole'), substr $cut, 0,
      length($cut) / 2);
    my ($told, $logged) = $sender->end;

    is_deeply [$told, messages($sentry), $logged],
      [[[READY, $sender->pid], [DONE, 1]], ['whole'], ''];
  };

  # Some systems tell the sender the connection was reset
  it 'ends quietly when its worker goes without reading what it told' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start;
    $sender->write_frames(config($sentry), frame(FLUSH, 1));
    IO::Select->new($sender->worker)->can_read(5);
    my ($told, $logged) = $sender->abandon;

    is_deeply [$told, $logged], [[], ''];
  };

  # A worker that stopped it before it was ready reads its READY only, and
  # not right away: what the sender tells after that must not block it
  it 'ends while its worker reads nothing once it ended' => sub {
    my $sentry = Sentry::Test::Server->start;
    my $sender = Local::SenderMain->start(sub { Time::HiRes::sleep(0.5) });
    setsockopt $sender->worker, SOL_SOCKET, SO_SNDBUF, 4 * 1024 * 1024;
    setsockopt $sender->worker, SOL_SOCKET, SO_RCVBUF, 1024;
    $sender->write_frames(config($sentry),
      map { frame(FLUSH, $_ . ('x' x 1000)) } 1 .. 300);
    shutdown $sender->worker, 1;
    my $exited = wait_for_exit($sender->pid, 10);
    close $sender->worker;

    ok $exited;
  };

  describe 'with a worker' => sub {

    # Upgraded on disk while the worker runs: the common case of a deploy
    it 'speaks the protocol before versions to a worker naming none' => sub {
      my $sentry = Sentry::Test::Server->start;
      my $sender = Local::SenderMain->start;
      $sender->write_frames(config($sentry), event('old worker'),
        frame(FLUSH, 1));
      my ($told, $logged) = $sender->end;

      is_deeply [$told, messages($sentry), $logged],
        [[[READY, $sender->pid], [DONE, 1], [FLUSHED, 1]], ['old worker'], ''];
    };

    it 'tells the newest protocol both speak' => sub {
      my $sentry = Sentry::Test::Server->start;
      my $sender = Local::SenderMain->start;
      $sender->write_frames(config($sentry, protocols => [0, 1]),
        event('new worker'));
      my ($told, $logged) = $sender->end;

      is_deeply [ready($told), messages($sentry), $logged],
        [
          { pid => $sender->pid, protocol => 1, protocols => [0, 1] },
          ['new worker'], ''
        ];
    };

    # The worker sends what it handed over itself: the sender must not
    # send it as well
    it 'declines a worker it shares no protocol with, handling nothing' =>
      sub {
        my $sentry = Sentry::Test::Server->start;
        my $sender = Local::SenderMain->start;
        $sender->write_frames(
          config($sentry, protocols => [5, 6]),
          frame(SESSIONS, sessions()),
          event('future worker'), frame(FLUSH, 1)
        );
        $sender->wait_for(READY, ready_payload_of($sender, [0, 1]));
        my $exited = wait_for_exit($sender->pid, 5);
        my ($told, $logged) = $sender->end;

        is_deeply [$exited, $told, messages($sentry), $logged],
        [!!1, [[READY, ready_payload_of($sender, [0, 1])]], [], ''];
      };

    # It would take any ready for the pid
    it 'ends without a word for a worker naming none it cannot speak to' =>
      sub {
        my $sentry = Sentry::Test::Server->start;
        my $sender = Local::SenderMain->start(sub {
          stub('Sentry::Internal::Transport::SenderProcess::Main',
            'protocols', sub ($class) { (1, 1) });
        });
        $sender->write_frames(config($sentry), event('old worker'));
        my $exited = wait_for_exit($sender->pid, 5);
        my ($told, $logged) = $sender->end;

        is_deeply [$exited, $told, messages($sentry), $logged],
        [!!1, [], [], ''];
      };
  };
};

# What the sender declining with the protocols it speaks tells
sub ready_payload_of ($sender, $protocols) {
  return encode_json({ pid => 0+ $sender->pid, protocols => $protocols });
}

runtests;
