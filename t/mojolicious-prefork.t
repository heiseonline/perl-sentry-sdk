use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::NeedsMojolicious;

use Config;
use Fcntl      qw(F_GETFD F_SETFD FD_CLOEXEC);
use File::Temp qw(tempdir);
use HTTP::Tiny;
use IO::Socket::INET;
use List::Util  qw(uniq);
use Mojolicious ();
use Local::Wait qw(wait_for_exit wait_until);
use POSIX       ();
use Sentry::Test::Server;

# A real Mojo::Server::Prefork: the SDK is initialized in the manager, the
# workers fork from it and are stopped by it. Slow: each test starts and
# stops a server.

plan skip_all => 'Preforking needs a real fork' if $Config{d_pseudofork};

use constant { _STARTUP_TIMEOUT => 20, _STOP_TIMEOUT => 20, };

my $Dir = tempdir(CLEANUP => 1);

# Each process tags its events, so that the test knows who captured what
my $APP = <<'APP';
use Mojolicious::Lite -signatures;

# END blocks run in reverse order: this one after the SDK's, once the
# process has completed its exit
END { mark('exited') }
use Sentry::SDK;
use Time::HiRes;

# Before the SDK's: the process has left its loop. Stays there while the
# test holds it (at most 30 seconds, for a test that failed before).
END {
  mark('exiting');
  my $until = Time::HiRes::time + 30;
  Time::HiRes::sleep(0.01)
    while -e "$ENV{SENTRY_TEST_DIR}/hold_exit" && Time::HiRes::time < $until;
}

sub mark ($what, $pid = $$) {
  open my $fh, '>', "$ENV{SENTRY_TEST_DIR}/$what.$pid" or die $!;
  close $fh;
}

plugin SentrySDK => {
  dsn                => $ENV{SENTRY_TEST_DSN},
  traces_sample_rate => 1,
  shutdown_timeout   => 5,
  http_timeout       => 30,
};
Sentry::SDK->get_global_scope->add_event_processor(sub ($event, $hint) {
  $event->{tags}{process} = "$$";
  return $event;
});

# In the manager, before the workers fork
Sentry::SDK->capture_message('manager');
Sentry::SDK->logger->info('manager');

# In each worker: its loop is the one of the manager
Mojo::IOLoop->next_tick(sub { Sentry::SDK->capture_message('worker') });

# The manager counts a worker once it has read its first heartbeat: one
# that exits before (e.g. at its accepts limit) failed to start, and the
# manager shuts down
hook before_server_start => sub ($server, $) {
  $server->on(heartbeat => sub ($server, $pid) { mark('counted', $pid) });
  $server->{'test.unwinding'} = bless { manager => $$ }, 'Unwinding';
};

# Freed with the server as a worker leaves the server's code: perl has
# undone the handlers Prefork set with local, no END block has run yet.
# Stays there while the test holds it (at most 30 seconds). Marks
# "unwinding" only if the handlers are undone already.
my $quit_outside_server = \$SIG{QUIT};

package Unwinding {
  sub DESTROY ($self) {
    return if $$ == $self->{manager};
    main::mark(\$SIG{QUIT} == $quit_outside_server ? 'unwinding' : 'too_early');
    my $until = Time::HiRes::time + 30;
    Time::HiRes::sleep(0.01)
      while -e "$ENV{SENTRY_TEST_DIR}/hold_unwinding"
      && Time::HiRes::time < $until;
  }
}

get '/die' => sub ($c) { die "boom\n" };
# Tells the test that the worker has the request
get '/slow' => sub ($c) {
  open my $fh, '>', $ENV{SENTRY_TEST_SLOW} or die $!;
  close $fh;
  Mojo::IOLoop->timer(1 => sub { $c->render(text => 'slow') });
};

# Blocks the worker, so that it misses its heartbeats, until the test
# unblocks it (at most 30 seconds, for a test that failed before)
get '/block' => sub ($c) {
  my $until = Time::HiRes::time + 30;
  Time::HiRes::sleep(0.01)
    until -e $ENV{SENTRY_TEST_UNBLOCK} || Time::HiRes::time > $until;
  $c->render(text => 'blocked');
};

app->log->level('fatal');
app->start;
APP

sub slurp ($file) {
  open my $fh, '<', $file or return '';
  local $/;
  return scalar <$fh>;
}

# The requests that carried envelopes, oldest first
sub received ($sentry) {
  return [grep { $_->{envelope} } $sentry->requests->@*];
}

# The workers that started so far and that the manager counts, by pid
sub workers ($sentry) {
  my @started = uniq map { payload($_)->{tags}{process} }
    grep { (payload($_)->{message} // '') eq 'worker' } received($sentry)->@*;
  return grep { -e "$Dir/counted.$_" } @started;
}

# Waits until $count workers started and the manager counts them, at most
# $timeout seconds; returns whether they did
sub started ($sentry, $count, $timeout = 10) {
  return !!wait_until(sub { workers($sentry) >= $count }, $timeout);
}

# Returns the pid of the manager and the server's URL once $workers workers
# have started. The server gets the socket of the test: a port picked
# before would be free for any other test until the server took it.
sub start_server ($sentry, $workers, @options) {
  my $app = "$Dir/app.pl";
  open my $fh, '>', $app or die $!;
  print {$fh} $APP;
  close $fh;
  unlink "$Dir/server.err", "$Dir/slow", "$Dir/unblock", "$Dir/hold_exit",
    "$Dir/hold_unwinding",
    glob "$Dir/{counted,unwinding,too_early,exiting,exited}.*";

  my $listen = IO::Socket::INET->new(
    LocalAddr => '127.0.0.1',
    LocalPort => 0,
    Listen    => 16,
    ReuseAddr => 1
  ) or die "Cannot listen: $!";
  my $pid = fork // die "Cannot fork: $!";
  if (!$pid) {
    POSIX::setpgid(0, 0);
    fcntl $listen, F_SETFD, fcntl($listen, F_GETFD, 0) & ~FD_CLOEXEC
      or POSIX::_exit(1);
    open STDOUT, '>', '/dev/null'       or POSIX::_exit(1);
    open STDERR, '>', "$Dir/server.err" or POSIX::_exit(1);
    local $ENV{SENTRY_TEST_DSN}     = $sentry->dsn;
    local $ENV{SENTRY_TEST_SLOW}    = "$Dir/slow";
    local $ENV{SENTRY_TEST_UNBLOCK} = "$Dir/unblock";
    local $ENV{SENTRY_TEST_DIR}     = $Dir;
    exec $^X, (map {"-I$_"} grep { !ref } @INC), $app, 'prefork', '-l',
      'http://127.0.0.1?fd=' . fileno($listen), '-P', "$Dir/prefork.pid", '-I',
      1, '-G', 10, '-w', $workers, @options
      or POSIX::_exit(1);
  }
  my $url = 'http://127.0.0.1:' . $listen->sockport;
  close $listen;

  if (!started($sentry, $workers, _STARTUP_TIMEOUT)) {
    kill 'KILL', -$pid;
    waitpid $pid, 0;
    die 'The server did not start: ', slurp("$Dir/server.err");
  }
  return ($pid, $url);
}

sub get ($url) {
  return HTTP::Tiny->new(timeout => 10)->get($url)->{status};
}

# Signals the manager and waits for the server to stop, killing all of it
# if it takes too long. Returns what it wrote to STDERR.
sub stop_server ($pid, $signal) {
  kill $signal, $pid;
  return wait_for_stop($pid, $signal);
}

# Waits for the server signalled to stop, as stop_server
sub wait_for_stop ($pid, $signal) {
  if (!wait_for_exit($pid, _STOP_TIMEOUT)) {
    kill 'KILL', -$pid;
    waitpid $pid, 0;
    die "The server did not stop on $signal\n";
  }
  kill 'KILL', -$pid;    # workers left behind
  return slurp("$Dir/server.err");
}

# The requests of an envelope whose first item matches
sub received_with ($sentry, $match) {
  return grep { $match->(payload($_), item_type($_)) } received($sentry)->@*;
}

# A request in a child process; returns a sub waiting for its status
sub request_in_background ($url) {
  my $pid = fork // die "Cannot fork: $!";
  POSIX::_exit(get($url) == 200         ? 0    : 1) if !$pid;
  return sub { waitpid $pid, 0; $? == 0 ? 'ok' : 'failed' };
}

sub payload   ($request) { $request->{envelope}->items->[0]->payload }
sub item_type ($request) { $request->{envelope}->items->[0]->type }

# The name of the request of an event, or of the root span (of a request)
# in a span envelope
sub request_name ($request) {
  my $payload = payload($request);
  return $payload->{transaction} if item_type($request) ne 'span';
  my ($root) = grep { $_->{is_segment} } $payload->{items}->@*;
  return $root && $root->{name};
}

sub describe_record ($record) {
  my $payload = payload($record);
  my $item    = item_type($record);
  return ['root_span', request_name($record)] if $item eq 'span';
  return [$item,
    $payload->{message}
      // ($payload->{exception}{values}[-1]{value} // '') =~ s/\n\z//r];
}

sub of_requests ($received) {
  return [sort { "@$a" cmp "@$b" }
    map { describe_record($_) }
    grep { (request_name($_) // '') =~ /\AGET / } $received->@*];
}

# How many processes used a connection, or a trace outside of requests
sub processes_by ($received, $key) {
  my %processes;
  $processes{ $key->($_) }{ payload($_)->{tags}{process} }++
    for grep { defined payload($_)->{tags}{process} } $received->@*;
  return [uniq sort map { scalar keys $_->%* } values %processes];
}

describe 'Mojolicious::Plugin::SentrySDK under Mojo::Server::Prefork' => sub {
  it 'keeps the manager and the workers apart' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 2);
    get("$url/die") for 1 .. 4;
    my $stderr   = stop_server($pid, 'QUIT');
    my $received = received($sentry);

    my @outside = grep { !defined request_name($_) } $received->@*;
    is_deeply {
      messages => [sort map { payload($_)->{message} // () } @outside],
      processes_per_connection =>
        processes_by($received, sub { $_[0]{connection} }),
      processes_per_trace => processes_by(
        [grep { defined payload($_)->{message} } @outside],
        sub { payload($_[0])->{contexts}{trace}{trace_id} }
      ),
      requests => scalar of_requests($received)->@*,
      stderr   => $stderr,
      },
      {
        messages                 => ['manager', 'worker', 'worker'],
        processes_per_connection => [1],
        processes_per_trace      => [1],
        requests                 => 8,
        stderr                   => '',
      };
  };

  # Else each worker would hold a copy of it, open until it sends itself
  it 'closes the connection of the manager before the workers fork' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid)  = start_server($sentry, 1);
    my $closed = sub {
      my ($manager)
        = grep { (payload($_)->{message} // '') eq 'manager' }
        received($sentry)->@*;
      return $manager && grep { $_ == $manager->{connection} }
        $sentry->closed_connections->@*;
    };
    $sentry->wait_until($closed, 5);
    my $closed_while_running = !!$closed->();
    my $stderr               = stop_server($pid, 'QUIT');

    is_deeply [$closed_while_running, $stderr], [!!1, ''];
  };

  # It serves no requests: its logs would wait for its exit. The workers
  # fork after the log.
  it 'sends what the manager logs while it runs, once' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid)  = start_server($sentry, 2);
    my $logs   = sub {
      return [received_with($sentry, sub ($payload, $type) { $type eq 'log' })
      ];
    };
    my $closed = sub {
      my ($log) = $logs->()->@*;
      return $log && grep { $_ == $log->{connection} }
        $sentry->closed_connections->@*;
    };
    $sentry->wait_until($closed, 10);
    my $closed_while_running = !!$closed->();
    my $stderr               = stop_server($pid, 'QUIT');

    is_deeply [
      $closed_while_running,
      [map { $_->{body} } map { payload($_)->{items}->@* } $logs->()->@*],
      $stderr
      ],
      [!!1, ['manager'], ''];
  };

  it 'sends what a worker stopped gracefully has pending, once' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 1);

    # Answers once the worker was told to stop and sent the root span
    $sentry->hold;
    my $response = request_in_background("$url/slow");
    wait_until(sub { -e "$Dir/slow" });
    kill 'QUIT', $pid;
    $sentry->wait_until(sub { of_requests(received($sentry))->@* });
    $sentry->release;
    my $stderr = wait_for_stop($pid, 'QUIT');

    is_deeply [
      $response->(),
      of_requests(received($sentry)),
      [grep { payload($_)->{exception} } received($sentry)->@*], $stderr
      ],
      ['ok', [['root_span', 'GET /slow']], [], ''];
  };

  it 'sends the events of a worker that reached its accepts limit' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 1, '-a', 1);
    my @statuses = get("$url/die");

    # Else the replacement could get the request before the manager counts
    # it, and exit at its limit before as well
    started($sentry, 2) or die "No worker replaced the first one\n";
    push @statuses, get("$url/die");
    my $stderr = stop_server($pid, 'QUIT');

    is_deeply [\@statuses, of_requests(received($sentry)), $stderr],
      [
        [500, 500],
        [(['event', 'boom']) x 2, (['root_span', 'GET /die']) x 2], ''
      ];
  };

  # The worker exits at its accepts limit and gets QUIT while it sends:
  # from systemd, which signals every process of the service, and from the
  # manager, which has not learned yet that the worker is stopping. On
  # Mojolicious 8 a worker waiting for Sentry may stay in its loop instead
  # of reaching its exit (seen on CI with 8.17): the exit cannot be brought
  # about there.
  it 'lets an exiting worker wait for Sentry, though told to stop' =>
    { skip => Mojolicious->VERSION < 9
      ? 'the worker cannot be held at its exit with Mojolicious 8'
      : undef } => sub {

      # Answers only after the signal: the worker still waits for the
      # answer
      my $sentry = Sentry::Test::Server->start;
      my ($pid, $url) = start_server($sentry, 1, '-a', 1);
      my ($worker) = workers($sentry);
      $sentry->hold;
      my $status = get("$url/die");

      # The event or the root span, whichever the worker sends first: the
      # other waits for its connection, held as well
      $sentry->wait_until(sub { of_requests(received($sentry))->@* })
      or die "The worker sent nothing\n";

      # Told to stop at its exit, while it waits for Sentry there
      wait_until(sub { -e "$Dir/exiting.$worker" })
      or die "The worker did not reach its exit\n";
      kill 'QUIT', -$pid;
      $sentry->release;
      my $stderr = stop_server($pid, 'QUIT');

      is_deeply {
        status   => $status,
        requests => of_requests(received($sentry)),
        exited   => !!-e "$Dir/exited.$worker",
        stderr   => $stderr,
      },
      {
        status   => 500,
        requests => [['event', 'boom'], ['root_span', 'GET /die']],
        exited   => !!1,
        stderr   => '',
      };
      };

  # Prefork set the QUIT handler of the worker within the manager's local:
  # perl undoes it as the worker leaves its loop, before the END blocks of
  # the application, which run before the SDK's
  it 'lets a worker leaving its loop send, though told to stop' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 1, '-a', 1);
    my ($worker) = workers($sentry);
    open my $fh, '>', "$Dir/hold_exit" or die $!;
    close $fh;
    my $status = get("$url/die");
    wait_until(sub { -e "$Dir/exiting.$worker" })
      or die "The worker did not reach its exit\n";
    kill 'QUIT', $worker;
    unlink "$Dir/hold_exit";
    my $stderr = stop_server($pid, 'QUIT');

    is_deeply {
      status   => $status,
      requests => of_requests(received($sentry)),
      exited   => !!-e "$Dir/exited.$worker",
      stderr   => $stderr,
      },
      {
        status   => 500,
        requests => [['event', 'boom'], ['root_span', 'GET /die']],
        exited   => !!1,
        stderr   => '',
      };
  };

  # Earlier still: between leaving the server's code, where perl undid the
  # handler, and the first END block. Under load, the QUIT the manager
  # sends on its own stop lands there.
  it 'lets a worker leaving the server send, though told to stop' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 1, '-a', 1);
    my ($worker) = workers($sentry);
    open my $fh, '>', "$Dir/hold_unwinding" or die $!;
    close $fh;
    my $status = get("$url/die");
    wait_until(sub { -e "$Dir/unwinding.$worker" })
      or die "The worker did not leave the server after perl undid its "
      . "handlers\n";
    die "The worker left the server after its END blocks\n"
      if -e "$Dir/exiting.$worker";
    kill 'QUIT', $worker;
    unlink "$Dir/hold_unwinding";
    my $stderr = stop_server($pid, 'QUIT');

    is_deeply {
      status   => $status,
      requests => of_requests(received($sentry)),
      exited   => !!-e "$Dir/exited.$worker",
      stderr   => $stderr,
      },
      {
        status   => 500,
        requests => [['event', 'boom'], ['root_span', 'GET /die']],
        exited   => !!1,
        stderr   => '',
      };
  };

  it 'sends the events of a worker stopped for missing heartbeats' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 1, '-H', 2);
    my $response = request_in_background("$url/block");

    # The manager replaces it, without being told to stop
    started($sentry, 2) or die "No worker replaced the blocked one\n";
    open my $fh, '>', "$Dir/unblock" or die $!;
    close $fh;
    my $status = $response->();
    my $stderr = stop_server($pid, 'QUIT');

    is_deeply [
      $status,                        scalar workers($sentry),
      of_requests(received($sentry)), $stderr
      ],
      ['ok', 2, [['root_span', 'GET /block']], ''];
  };
};

runtests;
