use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::HttpServer;
use Mock::Sentry::Delivery;
use Scalar::Util qw(weaken);
use Local::Wait qw(wait_until);
use Sentry::DSN;
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Local::SenderProcess qw(:all);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Runtime qw(FASTCGI);
use Sentry::SDK;
use Sentry::Transport::Http;
use Sentry::Internal::Transport::SenderHost;

# A transport like init's for $sentry, posting what it sends itself with
# $delivery
sub transport_with($sentry, $delivery) {
  return Sentry::Transport::Http->new(
    dsn => Sentry::DSN->parse(dsn($sentry))->value,
    sender_options($sentry)->%{qw(
      send_client_reports transport_compression_level
    )},
    delivery => $delivery,
    loop_delivery => $delivery->loop,
  );
}

# Gone, or a zombie where nothing reaps the orphan (e.g. in a container
# whose first process is the test). Not by ps: the SDK records commands.
sub has_ended($pid) {
  open my $stat, '<', "/proc/$pid/stat" or return !kill 0, $pid;
  return (split ' ', scalar readline $stat)[2] eq 'Z';
}

# An envelope of the session counts of a request
sub sessions() {
  return Sentry::Envelope->new->add_item(
    Sentry::Envelope::Item->new(type => 'sessions', payload => {
      attrs => { release => 'app@1.0' },
      aggregates => [{ started => '2026-12-13T10:00:00.000Z', exited => 1 }],
    }),
  );
}

# Senders that are killed or disconnected: what they got and what they did
# not get yet
describe_sender_process sub {
  describe 'in a process serving requests' => sub {
    before each => sub { Sentry::Internal::Runtime->serves_requests(FASTCGI) };

    it 'counts what a killed sender got as lost, and sends itself until another may start' => sub {
      # The killed sender's request stays unanswered
      my $sentry = Local::HttpServer->start(undef, Local::HttpServer->ok);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });

      Sentry::SDK->capture_message('in flight');
      my $sender = sender();
      started($sender);
      $sentry->wait_for_request or die "Sentry got no request\n";
      kill_sender($sender);

      stderr_of {
        Sentry::SDK->capture_message('after');
        Sentry::SDK->flush(5);
      };

      # No new sender within 30 seconds of the last
      is_deeply [discarded(), sent($sentry)->[-1], $sender->is_running],
        [
          [
            {
              reason => 'internal_sdk_error',
              category => 'error',
              quantity => 1,
            },
          ],
          'after',
          !!0,
        ];
    };

    it 'sends itself what a killed sender did not get' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = stopped_sender($sentry);

      $transport->send_envelope(event('written'));
      $transport->send_envelope(unwritable_event('unwritten'));
      kill_sender($sender);
      stderr_of { Sentry::SDK->flush(5) };

      is_deeply [discarded(), sent($sentry)],
        [
          [
            {
              reason => 'internal_sdk_error',
              category => 'error',
              quantity => 1,
            },
          ],
          ['unwritten'],
        ];
    };

    # There may be no next event for long
    it 'sends what a killed sender did not get when a request ends' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = stopped_sender($sentry);

      $transport->send_envelope(unwritable_event('unwritten'));
      kill_sender($sender);
      stderr_of { Sentry::Internal::Transport::SenderHost->pump_all };

      is_deeply sent($sentry), ['unwritten'];
    };

    # The sender outlives the transport that started it, e.g. after init
    # with the same options: the next one's envelopes must not wait. Stopped
    # only after the init, whose flush would wait for it until it timed out.
    it 'sends what a killed sender did not get after its transport is gone' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my (undef, $sender) = running_sender($sentry);
      Sentry::SDK->init(sender_options($sentry));
      my $transport = Sentry::Internal::Client::Cores->current->transport;
      kill 'STOP', $sender->pid;

      $transport->send_envelope(unwritable_event('unwritten'));
      kill_sender($sender);
      stderr_of { Sentry::Internal::Transport::SenderHost->pump_all };

      is_deeply [sender() == $sender, sent($sentry)], [!!1, ['unwritten']];
    };

    # The sender outlives its transport: what it leaves goes the way of the
    # transport in effect, not of the one that started it, which must not
    # be kept alive by it
    it 'leaves what a killed sender did not get to the transport in effect' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($first, $second) = map { Mock::Sentry::Delivery->new } 1 .. 2;
      my (undef, $sender) = running_sender(
        $sentry,
        transport => transport_with($sentry, $first),
      );
      my $replaced = Sentry::Internal::Client::Cores->current->transport;
      weaken $replaced;
      Sentry::SDK->init(
        sender_options($sentry, transport => transport_with($sentry, $second)),
      );
      my $transport = Sentry::Internal::Client::Cores->current->transport;
      kill 'STOP', $sender->pid;

      $transport->send_envelope(unwritable_event('unwritten'));
      kill_sender($sender);
      stderr_of { Sentry::Internal::Transport::SenderHost->pump_all };

      is_deeply
        [
          sender() == $sender,
          (
            map { [map { $_->{body}{message} } $_->requests->@*] }
              $first,
              $second
          ),
          defined $replaced,
        ],
        [!!1, [], ['unwritten'], !!0];
    };

    it 'sends itself what a disconnected sender did not get' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = stopped_sender($sentry);
      my $child = $sender->pid;

      $transport->send_envelope(unwritable_event('unwritten'));
      $transport->disconnect;
      kill 'KILL', $child;

      is_deeply [discarded(), sent($sentry)], [[], ['unwritten']];
    };

    # The sender counts sessions as it reads them: those it did not read
    # are the worker's to send, once
    describe 'the sessions a sender did not get' => sub {
      my ($sentry, $delivery, $transport, $sender);
      before each => sub {
        $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        $delivery = Mock::Sentry::Delivery->new;
        ($transport, $sender) = stopped_sender(
          $sentry,
          transport => transport_with($sentry, $delivery),
        );
        $transport->send_envelope(unwritable_event('unwritten'));
        $transport->send_envelope(sessions());
      };
      my $sent = sub () {
        [
          map {
            $_->{envelope}{items}[0]{header}{type}
          } $delivery->requests->@*,
        ];
      };

      # It reads the rest of what it got, an envelope cut off, and ends
      it 'are sent once it was disconnected, by this process only' => sub {
        my $child = $sender->pid;
        $transport->disconnect;
        kill 'CONT', $child;
        my $ended = wait_until(sub { has_ended($child) }, 10);

        is_deeply [$sent->(), sent($sentry->finish(1)), !!$ended],
          [[qw(event sessions)], [], !!1];
      };

      it 'are sent once it was killed' => sub {
        kill_sender($sender);
        stderr_of { Sentry::Internal::Transport::SenderHost->pump_all };

        is_deeply $sent->(), [qw(event sessions)];
      };
    };

    # E.g. before a preforking server forks its workers
    it 'sends what it got when disconnected, then starts anew' => sub {
      my $sentry = Local::HttpServer->start(
        Local::HttpServer->deferred,
        Local::HttpServer->ok,
      );
      Sentry::SDK->init({
        dsn => dsn($sentry),
        send_client_reports => 0,
        http_timeout => 60,
      });

      # Disconnected while it waits for Sentry's answer
      Sentry::SDK->capture_message('before');
      $sentry->wait_for_request or die "Sentry got no request\n";
      Sentry::Internal::Client::Cores->current->transport->disconnect;
      Sentry::SDK->capture_message('after');
      $sentry->answer;
      Sentry::SDK->flush(5);

      is_deeply [discarded(), sent($sentry)], [[], [qw(before after)]];
    };

    # Such as a server's group gets them (systemd, Apache, Ctrl-C), also
    # when the worker stays: the sender ends with its worker, not before
    it 'keeps sending after the signals that stop servers' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = running_sender($sentry);
      kill $_, started($sender) for qw(HUP INT PIPE QUIT TERM USR1 USR2);
      $transport->send_envelope(event('after the signals'));
      Sentry::SDK->flush(5);

      is_deeply [discarded(), sent($sentry), $sender->is_running],
        [[], ['after the signals'], !!1];
    };
  };
};

runtests;
