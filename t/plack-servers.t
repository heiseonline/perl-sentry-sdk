use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Plack::Runner; require HTTP::Server::PSGI; 1 }
    or Test::More::plan(skip_all => 'Plack is not installed');
}

use File::Temp qw(tempdir);
use HTTP::Tiny;
use IO::Socket::INET;
use Local::HttpServer;
use POSIX ();
use Time::HiRes;

use constant _STARTUP_TIMEOUT => 20;
use constant OK               => "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";

# Real PSGI servers without a cleanup phase (psgix.cleanup), also preforking
# ones: the events of a request that died must leave its worker before the
# next request, which may never come
my @SERVERS = (
  ['HTTP::Server::PSGI'],
  # One worker: the requests of a test all reach the worker a first request
  # warmed up
  eval { require Starman; 1 } ? (['Starman', '--workers', 1]) : (),
);

my $Dir = tempdir(CLEANUP => 1);

# Records, in the worker, what is still queued once the request has died
my $PSGI = <<'PSGI';
use Plack::Builder;
use Sentry::Transport::Queue;

builder {
  enable sub {
    my $app = shift;
    sub {
      my $env      = shift;
      my $response = eval { $app->($env) };
      my $error    = $@;
      open my $fh, '>', $ENV{SENTRY_TEST_QUEUED} or die $!;
      print {$fh} Sentry::Transport::Queue->size, ' ',
        Sentry::Transport::Queue->is_held ? 'held' : 'free';
      close $fh;
      die $error if !$response;
      return $response;
    };
  };
  enable 'SentrySDK',
    dsn                => $ENV{SENTRY_TEST_DSN},
    traces_sample_rate => 1,

    # Sentry answers slowly on purpose, which a busy machine (the test jobs
    # run tests in parallel) stretches beyond the default 2 seconds
    http_timeout => 10;
  sub {
    my $env = shift;
    return [200, ['Content-Type' => 'text/plain'], ['hello']]
      if $env->{PATH_INFO} eq '/hello';
    die "boom\n";
  };
};
PSGI

sub free_port () {
  my $socket = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 1,
    ReuseAddr => 1
  ) or die "Cannot listen: $!";
  return $socket->sockport;
}

sub start_server ($server, $port, $sentry) {
  my $psgi = "$Dir/app.psgi";
  open my $fh, '>', $psgi or die $!;
  print {$fh} $PSGI;
  close $fh;

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    POSIX::setpgid(0, 0);
    open STDERR, '>', "$Dir/server.err" or die $!;
    open STDOUT, '>', '/dev/null'       or die $!;
    local $ENV{SENTRY_TEST_DSN}
      = 'http://key@127.0.0.1:' . $sentry->port . '/1';
    local $ENV{SENTRY_TEST_QUEUED} = "$Dir/queued";
    my ($name, @options) = $server->@*;
    exec(
      $^X, (map {"-I$_"} grep { !ref } @INC), '-MPlack::Runner', '-e',
      'my $r = Plack::Runner->new; $r->parse_options(@ARGV); $r->run', '--',
      '--server', $name, '-E', 'deployment', '--listen', "127.0.0.1:$port",
      @options,   $psgi
    ) or POSIX::_exit(1);
  }

  my $until = Time::HiRes::time + _STARTUP_TIMEOUT;
  until (IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port")) {
    die "The server did not start: ", _slurp("$Dir/server.err")
      if Time::HiRes::time > $until;
    Time::HiRes::sleep(0.1);
  }
  return $pid;
}

sub _slurp ($file) {
  open my $fh, '<', $file or return "$file: $!";
  local $/;
  return scalar <$fh>;
}

# The worker loads the application with its first request
sub warm_up ($port) {
  HTTP::Tiny->new->get("http://127.0.0.1:$port/hello")->{success}
    or die "The warm-up request failed\n";
  return;
}

sub envelope_types ($requests) {
  return [map { /"type":"(\w+)"/ ? $1 : 'unknown' } $requests->@*];
}

describe 'Plack::Middleware::SentrySDK under a real server' => sub {
  for my $server (@SERVERS) {
    it "sends the events of a failed request in its worker ($server->[0])" =>
      sub {
        my $sentry = Local::HttpServer->start((OK) x 2);
        my $port   = free_port();
        my $pid    = start_server($server, $port, $sentry);

        # The server must go also if the test dies
        my ($status, $queued, $sent) = eval {
          my $status
          = HTTP::Tiny->new->get("http://127.0.0.1:$port/")->{status};
          ($status, _slurp("$Dir/queued"), envelope_types($sentry->requests));
        };
        my $error = $@;
        kill 'TERM', -$pid;
        waitpid $pid, 0;
        die $error if $error;

        # Nothing queued or held in the worker, and Sentry has both
        is_deeply [$status, $queued, $sent],
        [500, '0 free', ['event', 'transaction']];
      };

    it "answers before sending ($server->[0])" => sub {
      my $sentry
        = Local::HttpServer->start(OK, Local::HttpServer->slow_ok(3));
      my $port = free_port();
      my $pid  = start_server($server, $port, $sentry);

      my ($response, $seconds, $sent) = eval {
        warm_up($port);
        my $start    = Time::HiRes::time;
        my $response = HTTP::Tiny->new->get("http://127.0.0.1:$port/hello");
        my $seconds  = Time::HiRes::time - $start;
        ($response, $seconds, envelope_types($sentry->requests));
      };
      my $error = $@;
      kill 'TERM', -$pid;
      waitpid $pid, 0;
      die $error if $error;

      # Sending first would take 3 seconds
      is_deeply [$response->@{qw(status content)}, $seconds < 1.5, $sent],
        [200, 'hello', 1, [('transaction') x 2]];
    };

    # Each worker hands its events to a sender process of its own
    it "serves the next request while sending ($server->[0])" => sub {
      my $sentry
        = Local::HttpServer->start(OK, (Local::HttpServer->slow_ok(1.5)) x 3);
      my $port = free_port();
      my $pid  = start_server($server, $port, $sentry);

      my ($statuses, $seconds, $sent) = eval {
        warm_up($port);
        my $http  = HTTP::Tiny->new(keep_alive => 0);
        my $start = Time::HiRes::time;
        my @statuses
          = map { $http->get("http://127.0.0.1:$port/hello")->{status} } 1 .. 3;
        my $seconds = Time::HiRes::time - $start;
        (\@statuses, $seconds, envelope_types($sentry->requests));
      };
      my $error = $@;
      kill 'TERM', -$pid;
      waitpid $pid, 0;
      die $error if $error;

      # Sending in the worker would delay the second and third request by
      # 1.5 seconds each
      is_deeply [$statuses, $seconds < 2.5, $sent],
        [[200, 200, 200], 1, [('transaction') x 4]];
    };
  }
};

runtests;
