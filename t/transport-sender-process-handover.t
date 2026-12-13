use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Local::HttpServer;
use Local::Wait qw(wait_until);
use Local::SenderProcess qw(:all);
use POSIX ();
use Sentry::Internal::Client::Cores ();
use Sentry::Envelope;
use Sentry::Internal::JSON qw(decode_json);
use Sentry::Internal::Process;
use Sentry::Envelope::Item;
use Sentry::Internal::Runtime qw(FASTCGI MOD_PERL MOJO PSGI);
use Sentry::SDK;
use Sentry::Internal::Transport::SenderProcess;
use Sentry::Instrumentation::Web::Request;

# The sender is no child of the test: in a container without init, nobody
# may reap it
sub is_gone($pid) {
  return !!1 if !kill 0, $pid;
  open my $fh, '<', "/proc/$pid/stat" or return !!0;
  return (split ' ', scalar <$fh>)[2] eq 'Z';
}

# Where a sender is used, and how envelopes get to it and are sent
package Local::NoPerl {
  use parent -norequire, 'Sentry::Internal::Transport::SenderProcess::Command';

  sub perl($class) {
    return undef;
  }
}

describe_sender_process sub {
  describe 'in a process serving requests' => sub {
    before each => sub { Sentry::Internal::Runtime->serves_requests(FASTCGI) };

    # Sentry answers only once the events are handed over: capturing that
    # waited for it would take until the server answers anyway (30 s)
    it 'hands events over without waiting, and flush waits for them' => sub {
      my $sentry = Local::HttpServer->start(
        Local::HttpServer->deferred,
        Local::HttpServer->ok,
      );
      Sentry::SDK->init({
        dsn => dsn($sentry),
        send_client_reports => 0,
        http_timeout => 60,
      });

      my ($capturing) = timed(sub {
        Sentry::SDK->capture_message($_) for qw(one two);
      });
      $sentry->answer;
      my $flushed = Sentry::SDK->flush(10);

      # Once flushed, Sentry has both, without waiting for them
      my @got = map { $sentry->wait_for_request(0) } 1 .. 2;

      is_deeply
        [$capturing < 5, $flushed, \@got, sender()->failed, sent($sentry)],
        [!!1, 1, [!!1, !!1], undef, [qw(one two)]];
    };

    # https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation:
    # the worker hands over each request's count, the sender counts on
    it 'counts the sessions of requests in the sender' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      Sentry::SDK->init({
        dsn => dsn($sentry),
        release => 'app@1.0',
        send_client_reports => 0,
      });
      for (1 .. 3) {
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($) {
          my $request = Sentry::Instrumentation::Web::Request->begin(
            name => 'GET /',
          );
          $request->finish(200);
          $request->release;
        });
      }
      # Not queued: neither waiting behind events nor taking their place
      my @queued = (sender()->pending, sender()->is_healthy);
      Sentry::SDK->flush(5);
      my @sessions = map { decode_json($_->payload) }
        grep { $_->type eq 'sessions' }
        map { Sentry::Envelope->parse((split /\r\n\r\n/, $_, 2)[1])->items->@* }
        $sentry->finish->requests->@*;

      is_deeply [@queued, \@sessions],
        [
          0,
          !!1,
          [
            {
              attrs => { release => 'app@1.0', environment => 'production' },
              aggregates => [
                {
                  started => $sessions[0]{aggregates}[0]{started},
                  exited => 3,
                },
              ],
            },
          ],
        ];
    };

    it 'names itself after its worker, whose name stays' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      local $0 = 'my worker';
      Sentry::SDK->capture_message('named');
      Sentry::SDK->flush(5);
      my %names = ($$ => 'my worker', sender()->pid => "sentry sender of $$");

      # Only whether: some systems show the environment after the name.
      # Unrecorded, the breadcrumb would end up in the events of later tests.
      is_deeply
        [
          map {
            index(CORE::readpipe("ps -o command= -p $_"), $names{$_}) == 0
          } sort keys %names,
        ],
        [!!1, !!1];
    };

    # Sentry answers only after the flush gave up: a flush overrunning its
    # timeout would wait until the server answers anyway (30 s)
    # With a real pause, of at most a quarter of a second
    it 'retries a connection closed without response itself' => sub {
      my $sentry = Local::HttpServer->start('', Local::HttpServer->ok);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      Sentry::SDK->capture_message('retried');
      my $flushed = Sentry::SDK->flush(10);

      is_deeply [$flushed, sent($sentry)], [1, [qw(retried retried)]];
    };

    # No application waits for it: it backs off past http_timeout, with
    # real pauses of 0.2, 0.4 and 0.8 seconds
    it 'retries in the background longer than http_timeout' => sub {
      my $sentry = Local::HttpServer->start(('') x 3, Local::HttpServer->ok);
      Sentry::SDK->init({
        dsn => dsn($sentry),
        send_client_reports => 0,
        http_timeout => 0.5,
      });
      Sentry::SDK->capture_message('retried');
      my $flushed = Sentry::SDK->flush(10);

      is_deeply [$flushed, sent($sentry)], [1, [('retried') x 4]];
    };

    # A prefork server's worker exiting while Sentry is down: the sender's
    # retries end within shutdown_timeout of it, not 30 seconds later
    it 'ends retrying within shutdown_timeout once its worker is gone' => sub {
      my $sentry = Local::HttpServer->start(('') x 50);
      Sentry::SDK->init({
        dsn => dsn($sentry),
        send_client_reports => 0,
        shutdown_timeout => 0.5,
      });
      my ($pid, $ending);

      # The sender's warning about the envelope it lost
      stderr_of {
        Sentry::SDK->capture_message('retried');
        $pid = started(sender());
        $sentry->wait_for_request or die "Sentry got no request\n";
        ($ending) = timed(sub {
          Sentry::Internal::Process->reset_for_tests;
          wait_until(sub { is_gone($pid) }, 20);
        });
      };

      is_deeply [$ending < 3, is_gone($pid)], [!!1, !!1];
    };

    it 'tells when flush runs out of time' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->deferred);
      Sentry::SDK->init({
        dsn => dsn($sentry),
        send_client_reports => 0,
        http_timeout => 60,
      });

      Sentry::SDK->capture_message('slow');
      my ($flushing, $flushed) = timed(sub { Sentry::SDK->flush(0.2) });
      $sentry->answer;

      is_deeply [$flushed, $flushing < 5, sent($sentry)], [!!0, !!1, ['slow']];
    };

    it 'starts a sender of its own in a forked child' => sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });
      Sentry::SDK->capture_message('parent');
      Sentry::SDK->flush(5);
      my $parents = sender()->pid;

      pipe my $reader, my $writer or die "pipe: $!";
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        close $reader;

        # As a prefork server's worker does when it serves a request
        Sentry::Internal::Runtime->serves_requests(FASTCGI);
        Sentry::SDK->capture_message('child');
        Sentry::SDK->flush(5);
        print {$writer} sender()->pid;
        close $writer;
        POSIX::_exit(0);
      }
      close $writer;
      my $childs = <$reader>;
      waitpid $pid, 0;

      is_deeply [$childs ne $parents, sent($sentry)], [1, [qw(parent child)]];
    };

    # logs.mdx, buffering: "a hard limit of 1000 queued log events", with
    # the up to 99 the client buffers. Those the sender process batches
    # count until sent, in envelopes of 100.
    it 'hands over 900 logs at most' => sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 8);
      my ($transport, $sender) = stopped_sender($sentry);
      my $logs = sub ($count) {
        return Sentry::Envelope->new->add_item(
          Sentry::Envelope::Item->for_batch(log => [
            map { { body => "log $_" } } 1 .. $count,
          ]),
        );
      };

      my $stderr =
        stderr_of { $transport->send_envelope($logs->(400)) for 1 .. 3 };
      my $discarded = discarded();
      kill 'CONT', $sender->pid;
      Sentry::SDK->flush(5);

      is_deeply
        [
          [map { $_->{category} } $discarded->@*],
          [
            map { $_->{quantity} }
              grep { $_->{category} eq 'log_item' }
              $discarded->@*,
          ],
          [map { $_->{reason} } $discarded->@*],
          sent($sentry),
          [$stderr =~ /(Too many logs handed over)/g],
        ],
        [
          ['log_byte', 'log_item'],
          [400],
          ['buffer_overflow', 'buffer_overflow'],
          [('log') x 8],
          ['Too many logs handed over'],
        ];
    };

    it 'drops envelopes beyond transport_queue_size' => sub {
      my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
      my (undef, $sender) = stopped_sender($sentry, transport_queue_size => 1);

      my $stderr = stderr_of {
        Sentry::SDK->capture_message($_) for qw(sent dropped dropped);
      };
      kill 'CONT', $sender->pid;
      Sentry::SDK->flush(5);

      is_deeply [discarded(), sent($sentry), $stderr =~ /busy, dropping/],
        [
          [{ reason => 'queue_overflow', category => 'error', quantity => 2 }],
          ['sent'],
          1,
        ];
    };

    # E.g. at exit, when Sentry is slow
    it 'sends events before transactions it got meanwhile' => sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 4);
      my ($transport, $sender) = stopped_sender($sentry);

      my $transaction = Sentry::Envelope->new->add_item(
        Sentry::Envelope::Item->new(type => 'transaction'),
      );
      $transport->send_envelope($_)
        for $transaction, event('first'), $transaction, event('second');
      kill 'CONT', $sender->pid;
      my $flushed = Sentry::SDK->flush(10);

      is_deeply [$flushed, $sender->pending, sent($sentry)],
        [1, 0, [qw(first second transaction transaction)]];
    };

    it 'sends without a sender that cannot start' => sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
      Sentry::SDK->init({ dsn => dsn($sentry), send_client_reports => 0 });

      local @INC = (sender_lib('die "broken\\n";'), @INC);
      my $stderr = stderr_of {
        Sentry::SDK->capture_message($_) for qw(first second);
        Sentry::SDK->flush(5);
      };

      is_deeply [sent($sentry), [$stderr =~ /(could not start)/]],
        [[qw(first second)], ['could not start']];
    };

    # E.g. under mod_perl, $^X being the web server, with perl moved away
    # from where it was configured to be installed
    it 'sends without a sender where it finds no perl to run' => sub {
      my $sender = Sentry::Internal::Transport::SenderProcess->new(
        config => {},
        command => 'Local::NoPerl',
      );
      my $taken;
      my $stderr = stderr_of { $taken = $sender->send(event('here')) };

      is_deeply [$taken, $sender->failed, $sender->is_usable, $stderr],
        [
          !!0,
          'No perl to run found',
          !!0,
          '[Sentry::Transport::SenderProcess] WARNING: No perl to run found;' .
            " sending without sender process\n",
        ];
    };

    it 'is not used with background_sender off' => sub {
      Sentry::SDK->init({
        dsn => 'http://key@127.0.0.1:9/1',
        background_sender => 0,
      });
      is sender(), undef;
    };
  };

  # Many workers (mod_perl), or a loop sending in the background already
  it 'is used under mod_perl and Mojo::IOLoop with background_sender on' => sub {
    my %used;
    for my $server (MOD_PERL, MOJO, PSGI) {
      for my $on (undef, 1) {
        Sentry::Internal::Runtime->serves_requests($server);
        Sentry::SDK->init({
          dsn => 'http://key@127.0.0.1:9/1',
          background_sender => $on,
        });
        my $transport = Sentry::Internal::Client::Cores->current->transport;
        $used{$server}{$on // 'default'} = !!$transport->sender_process(1);
        Sentry::Internal::Process->reset_for_tests;
      }
    }

    is_deeply \%used, {
      mod_perl => { default => !!0, 1 => !!1 },
      mojo => { default => !!0, 1 => !!1 },
      psgi => { default => !!1, 1 => !!1 },
    };
  };

  it 'is not used by short processes (CGI, scripts)' => sub {
    Sentry::SDK->init({ dsn => 'http://key@127.0.0.1:9/1' });
    is sender(), undef;
  };
};

runtests;
