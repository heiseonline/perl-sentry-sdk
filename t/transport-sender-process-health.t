use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::HttpServer;
use Local::SenderProcess            qw(:all);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Runtime       qw(FASTCGI);
use Sentry::SDK;
use Sentry::Test::Clock;

# Whether the sender keeps up and sends, as Sentry::Transport->is_healthy
# tells the client
describe_sender_process sub {
  describe 'in a process serving requests' => sub {
    before each => sub {
      Sentry::Internal::Runtime->serves_requests(FASTCGI);
    };

    it 'is unhealthy while its queue is full' => sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
      my ($transport, $sender)
        = stopped_sender($sentry, transport_queue_size => 2);

      my @healthy = $transport->is_healthy;
      $transport->send_envelope(event('queued'));
      push @healthy, $transport->is_healthy;
      $transport->send_envelope(event('full'));
      push @healthy, $transport->is_healthy;
      kill 'CONT', $sender->pid;
      Sentry::SDK->flush(5);

      is_deeply [@healthy, $transport->is_healthy, sent($sentry)],
        [!!1, !!1, !!0, !!1, [qw(queued full)]];
    };

    it 'is unhealthy while its socket takes no more' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my ($transport, $sender) = stopped_sender($sentry);

      $transport->send_envelope(unwritable_event('unwritten'));
      my $healthy = $transport->is_healthy;
      kill 'CONT', $sender->pid;
      Sentry::SDK->flush(5);

      is_deeply [$healthy, $transport->is_healthy, sent($sentry)],
        [!!0, !!1, ['unwritten']];
    };

    it 'is unhealthy while its sender says Sentry rate-limits' => sub {
      my $sentry
        = Local::HttpServer->start(
            "HTTP/1.1 200 OK\r\nX-Sentry-Rate-Limits: 60:span:organization\r\n"
          . "Content-Length: 0\r\n\r\n");
      my $clock = Sentry::Test::Clock->freeze;
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      my $transport = Sentry::Internal::Client::Cores->current->transport;

      Sentry::SDK->capture_message('limited');
      Sentry::SDK->flush(5);
      my @healthy = ($transport->is_healthy);
      $clock->advance(60);

      # The sender tells the seconds left, which its own clock counts
      is_deeply [@healthy, $transport->is_healthy, sent($sentry)],
        [!!0, !!1, ['limited']];
    };

    # Its state is a new one's: it tells once it is throttled itself
    it 'forgets what a previous sender told about throttling' => sub {
      my $sentry = Local::HttpServer->start(
        "HTTP/1.1 200 OK\r\nX-Sentry-Rate-Limits: 60:span:organization\r\n"
          . "Content-Length: 0\r\n\r\n",
        Local::HttpServer->ok
      );
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      my $transport = Sentry::Internal::Client::Cores->current->transport;
      Sentry::SDK->capture_message('first');
      Sentry::SDK->flush(5);
      my $throttled = $transport->is_healthy;

      $transport->disconnect;
      Sentry::SDK->capture_message('second');
      Sentry::SDK->flush(5);

      is_deeply [$throttled, $transport->is_healthy, sent($sentry)],
        [!!0, !!1, [qw(first second)]];
    };
  };
};

runtests;
