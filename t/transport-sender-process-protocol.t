use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::HttpServer;
use Local::SenderProcess            qw(:all);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Runtime       qw(FASTCGI);
use List::Util                      qw(sum0);
use Sentry::Envelope;
use Sentry::Instrumentation::Web::Request;
use Sentry::Internal::JSON qw(decode_json);
use Sentry::SDK;
use Sentry::Internal::Transport::SenderHost;
use Time::HiRes ();

# A worker whose sender process runs the modules on disk, of another SDK
# version after an upgrade (a package, cpanm, a deploy): they agree on the
# protocol between them, or the worker sends itself
describe_sender_process sub {
  before each => sub {
    Sentry::Internal::Runtime->serves_requests(FASTCGI);
  };

  it 'hands over to a sender of the protocol before versions' => sub {
    my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
    Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
    local @INC = (sender_lib_speaking(0, 0), @INC);

    my $stderr = stderr_of {
      Sentry::SDK->capture_message($_) for qw(first second);
      Sentry::SDK->flush(5);
    };

    is_deeply [!!sender()->pid, sent($sentry), $stderr],
      [!!1, [qw(first second)], ''];
  };

  # Nothing lost, nothing sent twice: the sender declined before it
  # handled anything
  it
    'sends itself, telling once, where the sender speaks no protocol of its' =>
    sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 4);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      local @INC = (sender_lib_speaking(2, 3), @INC);

      my $stderr = stderr_of {
        Sentry::SDK->capture_message($_) for qw(first second);
        Sentry::SDK->flush(5);
        Sentry::SDK->capture_message($_) for qw(third fourth);
        Sentry::SDK->flush(5);
      };

      is_deeply [
        sender()->is_running,
        [sort { $a cmp $b } sent($sentry)->@*],
        [$stderr =~ /^(.*sender.*)$/mg]
      ],
      [
        !!0,
        [qw(first fourth second third)],
        [
            '[Sentry::Transport::SenderProcess] WARNING: The sender process'
          . ' speaks protocols 2 to 3, this process 0 to 1; sending without'
          . ' sender process'
        ]
      ];
    };

  # E.g. before a server forks its workers, right after a sender of
  # another version started: what it got is its own only once it is ready
  describe 'stopped before its sender was ready' => sub {
    it 'leaves what it handed over to a sender that is ready' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      Sentry::SDK->init(sender_options($sentry));
      my $transport = Sentry::Internal::Client::Cores->current->transport;

      $transport->send_envelope(event('handed over'));
      $transport->disconnect;
      Sentry::SDK->flush(5);

      is_deeply [sent($sentry), discarded()], [['handed over'], []];
    };

    it 'sends itself what a declining sender got' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      Sentry::SDK->init(sender_options($sentry));
      my $transport = Sentry::Internal::Client::Cores->current->transport;
      local @INC = (sender_lib_speaking(2, 3), @INC);

      stderr_of {
        $transport->send_envelope(event('declined'));
        $transport->disconnect;
      };

      is_deeply [sent($sentry), !!sender()->failed], [['declined'], !!1];
    };

    # Once shutdown_timeout passed it cannot tell whether the sender will
    # take them or decline: sending them again could send them twice.
    # Telling a sender to drop what it got would race with its sending.
    it 'sends itself what a sender declining past shutdown_timeout got' =>
      { todo => 'undecidable without the sender confirming each envelope' } =>
      sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        Sentry::SDK->init(sender_options($sentry, shutdown_timeout => 0.2));
        my $transport = Sentry::Internal::Client::Cores->current->transport;
        local @INC = (
          sender_lib(<<~'PERL'),
            select undef, undef, undef, 1;
            do $REAL_MAIN or die $@ || $!;
            no warnings 'redefine';
            *Sentry::Internal::Transport::SenderProcess::Main::protocols
              = sub { (2, 3) };
            PERL
          @INC
        );

        stderr_of {
          $transport->send_envelope(event('late'));
          $transport->disconnect;
          Time::HiRes::sleep(1.5);
          Sentry::Internal::Transport::SenderHost->pump_all;
        };

        is_deeply sent($sentry), ['late'];
      };
  };

  # Handed over before the sender declined: it took them as it read them
  it 'sends itself the sessions a declining sender got' => sub {
    my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 3);
    Sentry::SDK->init({
      dsn => dsn($sentry), release => 'app@1.0', send_client_reports => 0 });
    local @INC = (sender_lib_speaking(2, 3), @INC);

    stderr_of {
      for (1 .. 3) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request
            = Sentry::Instrumentation::Web::Request->begin(name => 'GET /');
          $request->finish(200);
          $request->release;
        });
      }
      Sentry::SDK->flush(5);
    };
    my $exited
      = sum0 map { $_->{exited} // 0 }
      map        { decode_json($_->payload)->{aggregates}->@* }
      grep       { $_->type eq 'sessions' }
      map { Sentry::Envelope->parse((split /\r\n\r\n/, $_, 2)[1])->items->@* }
      $sentry->finish->requests->@*;

    is_deeply [$exited, !!sender()->failed], [3, !!1];
  };
};

runtests;
