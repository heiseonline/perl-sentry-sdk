use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval {
    require Plack::Runner;
    require HTTP::Server::PSGI;
    1;
  } or Test::More::plan(skip_all => 'Plack is not installed');
}

use File::Temp qw(tempdir);
use HTTP::Tiny;
use IO::Socket::INET;
use Local::HttpServer;
use Local::Wait qw(wait_until);
use POSIX ();

use constant _STARTUP_TIMEOUT => 20;

# Real PSGI servers without a cleanup phase (psgix.cleanup), also preforking
# ones: the events of a request that died must leave its worker before the
# next request, which may never come
my @SERVERS = (
  ['HTTP::Server::PSGI'],
  # One worker: the requests of a test all reach the worker a first request
  # warmed up
  eval {
    require Starman;
    1;
  }
    ? (['Starman', '--workers', 1])
    : (),
);

my $Dir = tempdir(CLEANUP => 1);

# Records, in the worker, what is still queued once the request has died
my $PSGI = <<'PSGI';
use Plack::Builder;
use Sentry::Internal::Transport::Queue;

builder {
  enable sub {
    my $app = shift;
    sub {
      my $env      = shift;
      my $response = eval { $app->($env) };
      my $error    = $@;
      open my $fh, '>', $ENV{SENTRY_TEST_QUEUED} or die $!;
      print {$fh} Sentry::Internal::Transport::Queue->size, ' ',
        Sentry::Internal::Transport::Queue->is_held ? 'held' : 'free';
      close $fh;
      die $error if !$response;
      return $response;
    };
  };
  # Longer than the test's client waits (see client() in the test)
  enable 'SentrySDK',
    dsn                => $ENV{SENTRY_TEST_DSN},
    traces_sample_rate => 1,
    http_timeout       => 60;
  sub {
    my $env = shift;
    return [200, ['Content-Type' => 'text/plain'], ['hello']]
      if $env->{PATH_INFO} eq '/hello';
    die "boom\n";
  };
};
PSGI

sub free_port() {
  my $socket = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen => 1,
    ReuseAddr => 1,
  ) or die "Cannot listen: $!";
  return $socket->sockport;
}

sub start_server($server, $port, $sentry) {
  my $psgi = "$Dir/app.psgi";
  open my $fh, '>', $psgi or die $!;
  print {$fh} $PSGI;
  close $fh;

  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    POSIX::setpgid(0, 0);
    open STDERR, '>', "$Dir/server.err" or die $!;
    open STDOUT, '>', '/dev/null' or die $!;
    local $ENV{SENTRY_TEST_DSN} =
      'http://key@127.0.0.1:' . $sentry->port . '/1';
    local $ENV{SENTRY_TEST_QUEUED} = "$Dir/queued";
    my ($name, @options) = $server->@*;
    exec(
      $^X,
      (map { "-I$_" } grep { !ref } @INC),
      '-MPlack::Runner',
      '-e',
      'my $r = Plack::Runner->new; $r->parse_options(@ARGV); $r->run',
      '--',
      '--server',
      $name,
      '-E',
      'deployment',
      '--listen',
      "127.0.0.1:$port",
      @options,
      $psgi,
    ) or POSIX::_exit(1);
  }

  wait_until(
    sub { IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port") },
    _STARTUP_TIMEOUT,
  ) or die 'The server did not start: ', _slurp("$Dir/server.err");
  return $pid;
}

sub _slurp($file) {
  open my $fh, '<', $file or return "$file: $!";
  local $/;
  return scalar <$fh>;
}

# The worker loads the application with its first request
sub warm_up($port) {
  HTTP::Tiny->new->get("http://127.0.0.1:$port/hello")->{success} or
    die "The warm-up request failed\n";
  return;
}

# Gives up long before the SDK would on a Sentry not answering (its
# http_timeout): a worker waiting for Sentry fails the request
sub client() {
  return HTTP::Tiny->new(keep_alive => 0, timeout => 10);
}

sub envelope_types($requests) {
  return [map { /"type":"(\w+)"/ ? $1 : 'unknown' } $requests->@*];
}

describe 'Plack::Middleware::SentrySDK under a real server' => sub {
  for my $server (@SERVERS) {
    it "sends the events of a failed request in its worker ($server->[0])" => sub {
      my $sentry = Local::HttpServer->start((Local::HttpServer->ok) x 2);
      my $port = free_port();
      my $pid = start_server($server, $port, $sentry);

      # The server must go also if the test dies
      my ($status, $queued, $sent) = eval {
        my $status = HTTP::Tiny->new->get("http://127.0.0.1:$port/")->{status};
        ($status, _slurp("$Dir/queued"), envelope_types($sentry->requests));
      };
      my $error = $@;
      kill 'TERM', -$pid;
      waitpid $pid, 0;
      die $error if $error;

      # Nothing queued or held in the worker, and Sentry has both
      is_deeply [$status, $queued, $sent], [500, '0 free', ['event', 'span']];
    };

    # Sentry answers only once the test has the response: a worker sending
    # before answering would wait for it until the client gave up
    it "answers before sending ($server->[0])" => sub {
      my $sentry = Local::HttpServer->start(
        Local::HttpServer->ok,
        Local::HttpServer->deferred,
      );
      my $port = free_port();
      my $pid = start_server($server, $port, $sentry);

      my ($response, $sent) = eval {
        warm_up($port);
        my $response = client()->get("http://127.0.0.1:$port/hello");
        ($response, envelope_types($sentry->answer->requests));
      };
      my $error = $@;
      kill 'TERM', -$pid;
      waitpid $pid, 0;
      die $error if $error;

      is_deeply [$response->@{qw(status content)}, $sent],
        [200, 'hello', [('span') x 2]];
    };

    # Each worker hands its events to a sender process of its own, which
    # waits for Sentry's first answer while the worker serves the others
    it "serves the next request while sending ($server->[0])" => sub {
      my $sentry = Local::HttpServer->start(
        Local::HttpServer->ok,
        (Local::HttpServer->deferred) x 3,
      );
      my $port = free_port();
      my $pid = start_server($server, $port, $sentry);

      my ($statuses, $sent) = eval {
        warm_up($port);
        my $http = client();
        my @statuses =
          map { $http->get("http://127.0.0.1:$port/hello")->{status} } 1 .. 3;
        (\@statuses, envelope_types($sentry->answer->requests));
      };
      my $error = $@;
      kill 'TERM', -$pid;
      waitpid $pid, 0;
      die $error if $error;

      is_deeply [$statuses, $sent], [[200, 200, 200], [('span') x 4]];
    };
  }
};

runtests;
