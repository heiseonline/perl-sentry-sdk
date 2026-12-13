use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::Fork qw(in_child);
use Local::HttpServer;
use Local::SenderProcess qw(:all);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Runtime qw(FASTCGI);
use List::Util qw(sum0);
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
  before each => sub { Sentry::Internal::Runtime->serves_requests(FASTCGI) };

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
  it 'sends itself, telling once, where the sender speaks no protocol of its' => sub {
    my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 4);
    Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
    local @INC = (sender_lib_speaking(2, 3), @INC);

    my $stderr = stderr_of {
      Sentry::SDK->capture_message($_) for qw(first second);
      Sentry::SDK->flush(5);
      Sentry::SDK->capture_message($_) for qw(third fourth);
      Sentry::SDK->flush(5);
    };

    is_deeply
      [
        sender()->is_running,
        [sort { $a cmp $b } sent($sentry)->@*],
        [$stderr =~ /^(.*sender.*)$/mg],
      ],
      [
        !!0,
        [qw(first fourth second third)],
        [
          '[Sentry::Transport::SenderProcess] WARNING: The sender process' .
            ' speaks protocols 2 to 3, this process 0 to 1; sending without' .
            ' sender process',
        ],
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

    # Past shutdown_timeout, the sender still tells whether it takes what
    # it got: it reads to the end of the socket, then ends
    describe 'past shutdown_timeout' => sub {
      my $transport;

      my %then = (
        ready => 'do $REAL_MAIN or die $@ || $!;',
        declining => <<~'PERL',
          do $REAL_MAIN or die $@ || $!;
          no warnings 'redefine';
          *Sentry::Internal::Transport::SenderProcess::Main::protocols
            = sub { (2, 3) };
          PERL
        ending => 'CORE::exit(0);',
      );

      # Senders that start late, then are as %then says
      my $slow_sender = sub ($sentry, $then, %options) {
        Sentry::SDK->init(
          sender_options($sentry, shutdown_timeout => 0.2, %options),
        );
        $transport = Sentry::Internal::Client::Cores->current->transport;
        return sender_lib("select undef, undef, undef, 1;\n$then{$then}");
      };

      it 'sends itself what a declining sender got, once it told' => sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        local @INC = ($slow_sender->($sentry, 'declining'), @INC);

        my $stopping;
        my $stderr = stderr_of {
          $transport->send_envelope(event('late'));
          ($stopping) = timed(sub { $transport->disconnect });
          Time::HiRes::sleep(1.5);
          Sentry::Internal::Transport::SenderHost->pump_all;
        };

        is_deeply
          [
            sent($sentry),
            $stopping < 1,
            !!sender()->failed,
            [$stderr =~ /^(.*sender.*)$/mg],
          ],
          [
            ['late'],
            !!1,
            !!1,
            [
              '[Sentry::Transport::SenderProcess] WARNING: The sender process' .
                ' speaks protocols 2 to 3, this process 0 to 1; sending' .
                ' without sender process',
            ],
          ];
      };

      it 'sends itself what a sender ending before it was ready got' => sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        local @INC = ($slow_sender->($sentry, 'ending'), @INC);

        my $flushed;
        my $stderr = stderr_of {
          $transport->send_envelope(event('late'));
          $transport->disconnect;
          $flushed = Sentry::SDK->flush(5);
        };

        is_deeply [sent($sentry), $flushed, [$stderr =~ /^(.*sender.*)$/mg]],
          [
            ['late'],
            !!1,
            [
              '[Sentry::Transport::SenderProcess] WARNING: The sender process' .
                ' ended before it was ready; sending without sender process',
            ],
          ];
      };

      # Handed over as they came: the sender takes them as it reads them
      it 'sends itself the sessions a declining sender got, once' => sub {
        my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
        local @INC = (
          $slow_sender->($sentry, 'declining', release => 'app@1.0'),
          @INC,
        );

        stderr_of {
          Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
            my $request = Sentry::Instrumentation::Web::Request->begin(
              name => 'GET /',
            );
            $request->finish(200);
            $request->release;
          });
          $transport->disconnect;
          Sentry::SDK->flush(5);
          Sentry::SDK->capture_message('after');
          Sentry::SDK->flush(5);
        };

        is_deeply sent($sentry), [qw(sessions after)];
      };

      it 'waits at flush for a sender to tell' => sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        local @INC = ($slow_sender->($sentry, 'declining'), @INC);

        my $flushed;
        stderr_of {
          $transport->send_envelope(event('late'));
          $transport->disconnect;
          $flushed = Sentry::SDK->flush(5);
        };

        is_deeply [sent($sentry), $flushed], [['late'], !!1];
      };

      # E.g. the workers a server forked after it stopped the sender
      it 'leaves what the sender of the parent got to the parent' => sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        local @INC = ($slow_sender->($sentry, 'declining'), @INC);

        my ($in_child, $flushed);
        stderr_of {
          $transport->send_envelope(event('late'));
          $transport->disconnect;
          ($in_child) = in_child(sub () {
            my ($seconds) = timed(sub { Sentry::SDK->flush(5) });
            return $seconds;
          });
          $flushed = Sentry::SDK->flush(5);
        };

        is_deeply [sent($sentry), $in_child < 1, $flushed],
          [['late'], !!1, !!1];
      };

      it 'leaves what it got to a sender that gets ready' => sub {
        my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
        local @INC = ($slow_sender->($sentry, 'ready'), @INC);

        $transport->send_envelope(event('late'));
        $transport->disconnect;
        my $flushed = Sentry::SDK->flush(5);

        is_deeply [sent($sentry), $flushed, discarded()], [['late'], !!1, []];
      };
    };
  };

  # Handed over before the sender declined: it took them as it read them
  it 'sends itself the sessions a declining sender got' => sub {
    my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 3);
    Sentry::SDK->init({
      dsn => dsn($sentry),
      release => 'app@1.0',
      send_client_reports => 0,
    });
    local @INC = (sender_lib_speaking(2, 3), @INC);

    stderr_of {
      for (1 .. 3) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request = Sentry::Instrumentation::Web::Request->begin(
            name => 'GET /',
          );
          $request->finish(200);
          $request->release;
        });
      }
      Sentry::SDK->flush(5);
    };
    is_deeply [exited_sessions($sentry), !!sender()->failed], [3, !!1];
  };
};

# The request sessions that ended well, by what Sentry got
sub exited_sessions($sentry) {
  return sum0 map { $_->{exited} // 0 }
    map { decode_json($_->payload)->{aggregates}->@* }
    grep { $_->type eq 'sessions' }
    map { Sentry::Envelope->parse((split /\r\n\r\n/, $_, 2)[1])->items->@* }
    $sentry->finish->requests->@*;
}

runtests;
