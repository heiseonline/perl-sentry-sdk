use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::HttpServer;
use Local::SenderProcess qw(:all);
use Sentry::Runtime      qw(FASTCGI);
use Sentry::SDK;
use Sentry::Transport::SenderProcess;

# Senders that are killed or disconnected: what they got and what they did
# not get yet
describe_sender_process sub {
  describe 'in a process serving requests' => sub {
    before each => sub {
      Sentry::Runtime->serves_requests(FASTCGI);
    };

    it
      'counts what a killed sender got as lost, and sends itself until another may start'
      => sub {
        # The killed sender's request stays unanswered
        my $sentry = Local::HttpServer->start(undef,
          (Local::HttpServer->ok) x 2);
        Sentry::SDK->init({ dsn => dsn($sentry) });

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
        my $running = $sender->is_running;
        my ($sent, $reported) = received($sentry);
        is_deeply [$reported, $sent->[-1], $running],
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
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
      my ($transport, $sender)
        = stopped_sender($sentry, send_client_reports => 1);

      $transport->send_envelope(event('written'));
      $transport->send_envelope(unwritable_event('unwritten'));
      kill_sender($sender);
      stderr_of { Sentry::SDK->flush(5) };

      is_deeply [reverse received($sentry)],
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
      stderr_of { Sentry::Transport::SenderProcess->pump_all };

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
        my $transport = Sentry::SDK->get_client->transport;
        kill 'STOP', $sender->_child;

        $transport->send_envelope(unwritable_event('unwritten'));
        kill_sender($sender);
        stderr_of { Sentry::Transport::SenderProcess->pump_all };

        is_deeply [$transport->_sender_process == $sender, sent($sentry)],
        [!!1, ['unwritten']];
      };

    it 'sends itself what a disconnected sender did not get' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = stopped_sender($sentry);
      my $child = $sender->_child;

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
      Sentry::SDK->get_client->transport->disconnect;
      Sentry::SDK->capture_message('after');
      $sentry->answer;
      Sentry::SDK->flush(5);

      is_deeply [discarded(), sent($sentry)], [[], [qw(before after)]];
    };
  };
};

runtests;
