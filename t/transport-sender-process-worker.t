use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Sentry::Internal::Client::Cores ();

use Local::Capture qw(stderr_of);
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use Local::HttpServer;
use Local::SenderProcess qw(:all);
use Local::Wait qw(wait_for_exit);
use POSIX ();

# Workers in a perl of their own: how they start their sender, and how
# they wait for it at exit
describe_sender_process sub {
  # A worker capturing an event and exiting, with $shutdown_timeout;
  # returns its pid
  my $exiting = sub ($sentry, $shutdown_timeout) {
    my $pid = fork // die "Cannot fork: $!";
    return $pid if $pid;
    exec $^X,
      (map { "-I$_" } grep { !ref } @INC),
      '-e',
      <<~'PERL',
        use Sentry::Internal::Runtime;
        use Sentry::SDK;
        Sentry::Internal::Runtime->serves_requests(Sentry::Internal::Runtime::FASTCGI);
        Sentry::SDK->init({
          dsn => $ARGV[0], shutdown_timeout => $ARGV[1],
          send_client_reports => 0, http_timeout => 4,
        });
        Sentry::SDK->capture_message('at exit');
        exit 3;
        PERL
      dsn($sentry),
      $shutdown_timeout or POSIX::_exit(127);
  };

  # The exit status of the worker $pid, once it ended
  my $status = sub ($pid) {
    waitpid $pid, 0;
    return $? >> 8;
  };

  # A worker serving requests running $code with perl's @switches;
  # returns how long it took and what it printed
  my $worker = sub ($switches, $code, @args) {
    return timed(sub {
      open my $output,
        '-|',
        $^X,
        $switches->@*,
        (map { "-I$_" } grep { !ref } @INC),
        '-e',
        <<~"PERL",
        use Sentry::Internal::Runtime;
        use Sentry::SDK;
        Sentry::Internal::Runtime->serves_requests(Sentry::Internal::Runtime::FASTCGI);
        $code
        PERL
        @args or die "Cannot run perl: $!";
      local $/;
      return scalar <$output>;
    });
  };
  my $sending = <<~'PERL';
    Sentry::SDK->init({ dsn => $ARGV[0], send_client_reports => 0 });
    Sentry::SDK->capture_message('worker');
    Sentry::SDK->flush(5);
    my $sender = Sentry::Internal::Client::Cores->current->transport->sender_process;
    print $sender->failed // ($sender->pid ? 'sender' : 'none');
    PERL

  it 'works under taint mode' => sub {
    my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
    my (undef, $output) =
      $worker->(['-T'], <<~"PERL", dsn($sentry), '/nowhere');
      # E.g. use lib "\$FindBin::Bin/lib"
      BEGIN { push \@INC, \$ARGV[1] }
      $sending
      PERL

    is_deeply [$output, sent($sentry)], ['sender', ['worker']];
  };

  # A relative lib (perl -Ilib) means another directory once the worker
  # changed its own; there, a decoy of the sender's module
  it 'loads the SDK it was loaded from after changing its directory' => sub {
    my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
    my $lib = File::Spec->abs2rel(
      File::Spec->rel2abs($INC{'Sentry/SDK.pm'}) =~ s{/Sentry/SDK\.pm\z}{}r,
    );
    return pass 'needs to run in the distribution' if $lib =~ /\A\.\./;

    my $elsewhere = tempdir(CLEANUP => 1);
    my $decoy = "$elsewhere/$lib/Sentry/Internal/Transport/SenderProcess";
    make_path($decoy);
    open my $fh, '>', "$decoy/Main.pm" or die "Cannot write: $!";
    print $fh qq{die "the decoy was loaded\\n";\n};
    close $fh;

    my (undef, $output) = $worker->(["-I$lib"], <<~"PERL", dsn($sentry));
      chdir '$elsewhere' or die "chdir: \$!";
      $sending
      PERL

    is_deeply [$output, sent($sentry)], ['sender', ['worker']];
  };

  # E.g. daemons that do not reap their children
  it 'starts with CHLD ignored while other children run' => sub {
    my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
    my ($seconds, $output) = $worker->([], <<~"PERL", dsn($sentry));
      \$SIG{CHLD} = 'IGNORE';
      POSIX::_exit(0) if !fork;    # a job
      # Closing what the worker's reader and the harness wait for
      if (!fork) { close STDOUT; close STDERR; exec 'sleep', 8 }
      $sending
      PERL

    # Waiting for the other child would take 8 seconds
    is_deeply [$output, $seconds < 6, sent($sentry)], ['sender', 1, ['worker']];
  };

  # As a server stopping its process group (systemd) right as a request
  # handed over its event: the sender, starting meanwhile, sends it once
  # the worker is gone
  it 'sends what it got when its process group gets TERM as it starts' => sub {
    my $sentry = Local::HttpServer->start(Local::HttpServer->ok);
    $worker->([], <<~'PERL', dsn($sentry));
      use POSIX ();
      POSIX::setpgid(0, 0) or die "setpgid: $!";
      Sentry::SDK->init({ dsn => $ARGV[0], send_client_reports => 0 });
      Sentry::SDK->capture_message('worker');
      kill TERM => 0;
      PERL

    is_deeply [$sentry->wait_for_request, sent($sentry)], [!!1, ['worker']];
  };

  # Sentry answers only when the test lets it: a worker not waiting for it
  # would be gone within moments of handing over the event
  it 'is waited for at exit, which keeps the exit status' => sub {
    my $sentry = Local::HttpServer->start(Local::HttpServer->deferred);
    my $pid = $exiting->($sentry, 30);
    $sentry->wait_for_request or die "Sentry got no request\n";
    my $exited = wait_for_exit($pid, 0.5);
    $sentry->answer;

    is_deeply [$exited, $status->($pid), sent($sentry)], [!!0, 3, ['at exit']];
  };

  it 'delays the exit at most by shutdown_timeout' => sub {
    my $sentry = Local::HttpServer->start(undef); # never answers
    my ($seconds, $exit_status);
    my $stderr = stderr_of {
      ($seconds, $exit_status) = timed(sub {
        $status->($exiting->($sentry, 0.5));
      });
    };
    $sentry->stop;

    is_deeply
      [
        $exit_status,
        $seconds < 3, # http_timeout: 4 seconds
        $stderr =~ /(Not all events were sent)/,
      ],
      [3, 1, 'Not all events were sent'];
  };
};

runtests;
