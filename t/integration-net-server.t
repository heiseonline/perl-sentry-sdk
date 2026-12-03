use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Config;

BEGIN {
  Test::More::plan(skip_all => 'Preforking needs a real fork')
    if $Config{d_pseudofork};
  eval { require Plack::Runner; require Starman; 1 }
    or Test::More::plan(skip_all => 'Starman is not installed');
}

use File::Temp qw(tempdir);
use IO::Socket::INET;
use Local::FakeSentry;
use POSIX ();
use Time::HiRes;

use constant { _STARTUP_TIMEOUT => 20, _STOP_TIMEOUT => 20 };

# A real Starman: its master, which serves no requests, loads the
# application and forks the workers after it logged
my $PSGI = <<'PSGI';
use Sentry::SDK;

Sentry::SDK->init({ dsn => $ENV{SENTRY_TEST_DSN} });
Sentry::SDK->logger->info('master');

sub { [200, ['Content-Type' => 'text/plain'], ['hello']] };
PSGI

my $Dir = tempdir(CLEANUP => 1);

# Starman's own messages go there, too
sub _slurp ($file) {
  open my $fh, '<', $file or return "$file: $!";
  local $/;
  return scalar <$fh>;
}

sub free_port () {
  my $socket = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 1,
    ReuseAddr => 1
  ) or die "Cannot listen: $!";
  return $socket->sockport;
}

sub start_server ($sentry, $port) {
  open my $fh, '>', "$Dir/app.psgi" or die $!;
  print {$fh} $PSGI;
  close $fh;

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    POSIX::setpgid(0, 0);
    open STDERR, '>', "$Dir/server.err" or POSIX::_exit(1);
    open STDOUT, '>', '/dev/null'       or POSIX::_exit(1);
    local $ENV{SENTRY_TEST_DSN} = $sentry->dsn;
    exec(
      $^X, (map {"-I$_"} grep { !ref } @INC), '-MPlack::Runner', '-e',
      'my $r = Plack::Runner->new; $r->parse_options(@ARGV); $r->run', '--',
      '--server', 'Starman', '--workers', 2, '-E', 'deployment', '--listen',
      "127.0.0.1:$port", "$Dir/app.psgi"
    ) or POSIX::_exit(1);
  }

  my $until = Time::HiRes::time + _STARTUP_TIMEOUT;
  until (IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port")) {
    if (Time::HiRes::time > $until) {
      kill 'KILL', -$pid;
      waitpid $pid, 0;
      die 'The server did not start: ', _slurp("$Dir/server.err");
    }
    Time::HiRes::sleep(0.1);
  }
  return $pid;
}

# Kills all of it if it takes too long
sub stop_server ($pid) {
  kill 'TERM', $pid;
  my $until = Time::HiRes::time + _STOP_TIMEOUT;
  while (waitpid($pid, POSIX::WNOHANG()) == 0) {
    if (Time::HiRes::time > $until) {
      kill 'KILL', -$pid;
      waitpid $pid, 0;
      die "The server did not stop\n";
    }
    Time::HiRes::sleep(0.1);
  }
  kill 'KILL', -$pid;    # workers left behind
  return;
}

describe 'Sentry::Integration::NetServer' => sub {
  it 'sends what the master of Starman logs while it runs, once' => sub {
    my $sentry = Local::FakeSentry->start;
    my $pid    = start_server($sentry, free_port());
    my $logs   = sub {
      return [grep { $_->{envelope}{items}[0]{header}{type} eq 'log' }
          $sentry->received->@*];
    };

    $sentry->wait_until(sub { $logs->()->@* }, 10);
    my $sent_while_running = scalar $logs->()->@*;

    # The master replaces a worker that died: it closes its connection
    # before it forks
    my $closed = sub {
      my ($log) = $logs->()->@*;
      return $log && grep { $_ == $log->{port} } $sentry->closed->@*;
    };
    my $closed_before = !!$closed->();
    my ($worker)      = split /\n/, `pgrep -P $pid`;
    kill 'KILL', $worker if $worker;
    $sentry->wait_until($closed, 10);
    my $closed_at_fork = !!$closed->();
    stop_server($pid);

    is_deeply [
      $sent_while_running,
      $closed_before,
      $closed_at_fork,
      [
        map { $_->{body} }
        map { $_->{envelope}{items}[0]{payload}{items}->@* } $logs->()->@*
      ],
      [grep {/\[Sentry\]| line \d+/} split /\n/, _slurp("$Dir/server.err")]
      ],
      [1, !!0, !!1, ['master'], []];
  };
};

runtests;
