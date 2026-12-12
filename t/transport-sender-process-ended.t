use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::HttpServer;
use Local::SenderProcess            qw(:all);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Runtime       qw(FASTCGI);
use Sentry::SDK;
use Sentry::Internal::Transport::SenderProcess;

# Senders that are killed or disconnected: what they got and what they did
# not get yet
describe_sender_process sub {
  describe 'in a process serving requests' => sub {
    before each => sub {
      Sentry::Internal::Runtime->serves_requests(FASTCGI);
    };

    it
      'counts what a killed sender got as lost, and sends itself until another may start'
      => sub {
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
          [{
            reason   => 'internal_sdk_error',
            category => 'error',
            quantity => 1
          }],
          'after',
          !!0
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
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = stopped_sender($sentry);

      $transport->send_envelope(unwritable_event('unwritten'));
      kill_sender($sender);
      stderr_of { Sentry::Internal::Transport::SenderProcess->pump_all };

      is_deeply sent($sentry), ['unwritten'];
    };

    # The sender outlives the transport that started it, e.g. after init
    # with the same options: the next one's envelopes must not wait. Stopped
    # only after the init, whose flush would wait for it until it timed out.
    it 'sends what a killed sender did not get after its transport is gone' =>
      sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        my (undef, $sender) = running_sender($sentry);
        Sentry::SDK->init(sender_options($sentry));
        my $transport = Sentry::Internal::Client::Cores->current->transport;
        kill 'STOP', $sender->pid;

        $transport->send_envelope(unwritable_event('unwritten'));
        kill_sender($sender);
        stderr_of { Sentry::Internal::Transport::SenderProcess->pump_all };

        is_deeply [sender() == $sender, sent($sentry)], [!!1, ['unwritten']];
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

    # E.g. before a preforking server forks its workers
    it 'sends what it got when disconnected, then starts anew' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->deferred,
        Local::HttpServer->ok);
      Sentry::SDK->init({
        dsn => dsn($sentry), send_client_reports => 0, http_timeout => 60 });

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
