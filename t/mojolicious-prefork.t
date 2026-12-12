use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Event qw(thrown_exception);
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
  batch_flush_interval => $ENV{SENTRY_TEST_BATCH_FLUSH_INTERVAL} // 5,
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
  $server->{'test.unwinding'} = bless {}, 'Unwinding';
};

# Freed with the server as a process leaves the server's code: perl has
# undone the handlers the server set with local, no END block has run yet.
# Only for a process the test holds there (at most 30 seconds): marks
# "unwinding" if the handlers are undone already, and logs, so that
# something is pending at its exit. Hypnotoad loads the application into a
# package of its own: hence the references.
my %outside_server = map { ($_ => \$SIG{$_}) } qw(QUIT USR2);
my $mark           = \&mark;

package Unwinding {
  sub DESTROY ($self) {
    my $hold = "$ENV{SENTRY_TEST_DIR}/hold_unwinding.$$";
    return if !-e $hold;
    my $undone = !grep { \$SIG{$_} != $outside_server{$_} } keys %outside_server;
    $mark->($undone ? 'unwinding' : 'too_early');
    Sentry::SDK->logger->info('unwinding');
    my $until = Time::HiRes::time + 30;
    Time::HiRes::sleep(0.01) while -e $hold && Time::HiRes::time < $until;
  }
}

# Run by hypnotoad (see start_hypnotoad)
app->config(
  hypnotoad => {
    listen             => [$ENV{SENTRY_TEST_LISTEN}],
    pid_file           => "$ENV{SENTRY_TEST_DIR}/hypnotoad.pid",
    workers            => 1,
    heartbeat_interval => 1,
    graceful_timeout   => 10,
  }
) if $ENV{SENTRY_TEST_LISTEN};

get '/die' => sub ($c) { die "boom\n" };
get '/log/:n' => sub ($c) {
  Sentry::SDK->logger->info('request ' . $c->param('n'));
  $c->render(text => 'logged');
};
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
  return _start(
    $sentry, $workers,
    sub ($app, $listen) {
      exec $^X, (map {"-I$_"} grep { !ref } @INC), $app, 'prefork', '-l',
        $listen, '-P', "$Dir/prefork.pid", '-I', 1, '-G', 10, '-w', $workers,
        @options;
    }
  );
}

# As start_server, with Mojo::Server::Daemon, which has no workers
sub start_daemon ($sentry) {
  return _start(
    $sentry, 0,
    sub ($app, $listen) {
      exec $^X, (map {"-I$_"} grep { !ref } @INC), $app, 'daemon', '-l',
        $listen;
    }
  );
}

# As start_server, with one worker of hypnotoad in the foreground. It runs
# itself again with $^X only: the paths go by PERL5LIB.
sub start_hypnotoad ($sentry) {
  my $hypnotoad = "$Dir/hypnotoad.pl";
  open my $fh, '>', $hypnotoad or die $!;
  print {$fh} <<~'PERL';
    use Mojo::Server::Hypnotoad;
    Mojo::Server::Hypnotoad->new->run($ENV{SENTRY_TEST_APP});
    PERL
  close $fh;
  return _start(
    $sentry, 1,
    sub ($app, $listen) {
      local $ENV{PERL5LIB} = join $Config{path_sep}, grep { !ref } @INC;
      local $ENV{SENTRY_TEST_APP}      = $app;
      local $ENV{SENTRY_TEST_LISTEN}   = $listen;
      local $ENV{HYPNOTOAD_FOREGROUND} = 1;
      exec $^X, $hypnotoad;
    }
  );
}

# $exec execs the server in the child, given the application and where to
# listen
sub _start ($sentry, $workers, $exec) {
  my $app = "$Dir/app.pl";
  open my $fh, '>', $app or die $!;
  print {$fh} $APP;
  close $fh;
  unlink "$Dir/server.err", "$Dir/slow", "$Dir/unblock", "$Dir/hold_exit",
    "$Dir/hypnotoad.pid",
    glob "$Dir/{counted,hold_unwinding,unwinding,too_early,exiting,exited}.*";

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
    $exec->($app, 'http://127.0.0.1?fd=' . fileno($listen));
    POSIX::_exit(1);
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

# Holds the process in the server's DESTROY (see the application)
sub hold_unwinding ($pid) {
  open my $fh, '>', "$Dir/hold_unwinding.$pid" or die $!;
  close $fh;
  return;
}

# Waits until the process held is there, after perl undid the server's
# handlers and before its END blocks, then sends it $signal and lets it go
sub signal_unwinding ($pid, $signal) {
  wait_until(sub { -e "$Dir/unwinding.$pid" })
    or die "Process $pid did not leave the server after perl undid its "
    . "handlers\n";
  die "Process $pid left the server after its END blocks\n"
    if -e "$Dir/exiting.$pid";
  kill $signal, $pid;
  unlink "$Dir/hold_unwinding.$pid";
  return;
}

# The bodies of the logs Sentry got, sorted
sub log_bodies ($sentry) {
  return [sort map { $_->{body} }
      map { payload($_)->{items}->@* }
      received_with($sentry, sub ($payload, $type) { $type eq 'log' })];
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
      // (thrown_exception($payload)->{value} // '') =~ s/\n\z//r];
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

  # Spec: telemetry/logs/#buffering. The loop sends them once due, the
  # requests need not.
  it 'sends the logs of the requests of its workers in batches' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid, $url) = start_server($sentry, 2);
    my @statuses = map { get("$url/log/$_") } 1 .. 10;
    my $batches  = sub {
      return grep { $_->{logs}[0] =~ /\Arequest/ } map {
        +{
          logs       => [map { $_->{body} } payload($_)->{items}->@*],
          connection => $_->{connection},
        }
      } received_with($sentry, sub ($payload, $type) { $type eq 'log' });
    };
    $sentry->wait_until(
      sub {
        (map { $_->{logs}->@* } $batches->()) == 10;
      },
      20
    );
    my $stderr   = stop_server($pid, 'QUIT');
    my @received = $batches->();

    # Each batch once, on a connection of its own; fewer than one per
    # request
    is_deeply [
      \@statuses,
      [sort { $a cmp $b } map { $_->{logs}->@* } @received],
      scalar(uniq map { $_->{connection} } @received) == @received,
      @received <= 4,
      $stderr
      ],
      [
        [(200) x 10],
        [sort { $a cmp $b } map {"request $_"} 1 .. 10],
        !!1, !!1, ''
      ];
  };

  # Logs not due yet go when a process exits: each once
  describe 'exiting with logs not yet due' => sub {
    around sub ($example) {
      local $ENV{SENTRY_TEST_BATCH_FLUSH_INTERVAL} = 30;
      $example->();
    };

    my $logs_of_requests = sub ($sentry) {
      return [sort grep {/\Arequest/} log_bodies($sentry)->@*];
    };

    it 'sends those of a worker of a stopped prefork server' => sub {
      my $sentry = Sentry::Test::Server->start;
      my ($pid, $url) = start_server($sentry, 1);
      my @statuses = map { get("$url/log/$_") } 1 .. 3;
      my $stderr   = stop_server($pid, 'QUIT');

      is_deeply [\@statuses, $logs_of_requests->($sentry), $stderr],
        [[(200) x 3], [map {"request $_"} 1 .. 3], ''];
    };

    it 'sends those of a daemon stopped with TERM' => sub {
      my $sentry = Sentry::Test::Server->start;
      my ($pid, $url) = start_daemon($sentry);
      my @statuses = map { get("$url/log/$_") } 1 .. 3;
      my $stderr   = stop_server($pid, 'TERM');

      is_deeply [\@statuses, $logs_of_requests->($sentry), $stderr],
        [[(200) x 3], [map {"request $_"} 1 .. 3], ''];
    };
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

  # A client (or a proxy) that closes the connection first makes the
  # transaction end only as the worker's loop stops: what it sends then
  # waits for Sentry at the exit as well, not in the loop
  it 'lets a worker whose client went away wait for Sentry at its exit' =>
    sub {
      my $sentry = Sentry::Test::Server->start;
      my ($pid, $url) = start_server($sentry, 1, '-a', 1);
      my ($worker) = workers($sentry);
      $sentry->hold;
      my ($port) = $url =~ /:(\d+)\z/;
      my $client = IO::Socket::INET->new(PeerAddr => "127.0.0.1:$port")
      or die "Cannot connect: $!";
      print {$client} "GET /die HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
      close $client;
      my $exits = !!wait_until(sub { -e "$Dir/exiting.$worker" });
      $sentry->release;
      my $stderr = stop_server($pid, 'QUIT');

      is_deeply {
        exits_while_sentry_waits => $exits,
        requests                 => of_requests(received($sentry)),
        stderr                   => $stderr,
      },
      {
        exits_while_sentry_waits => !!1,
        requests => [['event', 'boom'], ['root_span', 'GET /die']],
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
    hold_unwinding($worker);
    my $status = get("$url/die");
    signal_unwinding($worker, 'QUIT');
    my $stderr = stop_server($pid, 'QUIT');

    is_deeply {
      status   => $status,
      requests => of_requests(received($sentry)),
      logs     => log_bodies($sentry),
      exited   => !!-e "$Dir/exited.$worker",
      stderr   => $stderr,
      },
      {
        status   => 500,
        requests => [['event', 'boom'], ['root_span', 'GET /die']],
        logs     => ['manager',         'unwinding'],
        exited   => !!1,
        stderr   => '',
      };
  };

  # Its manager gone, a worker exits from its loop without graceful stop.
  # systemd signals every process of the service.
  it 'lets a worker whose manager is gone send, though told to stop' => sub {
    my $sentry   = Sentry::Test::Server->start;
    my ($pid)    = start_server($sentry, 1);
    my ($worker) = workers($sentry);
    hold_unwinding($worker);
    kill 'KILL', $pid;
    waitpid $pid, 0;
    signal_unwinding($worker, 'QUIT');
    wait_until(sub { -e "$Dir/exited.$worker" || !kill 0, $worker })
      or die "The worker did not exit\n";
    my $stderr = wait_for_stop($pid, 'KILL');

    # The manager may have sent its log before it was killed, or not
    is_deeply {
      logs   => [grep { $_ ne 'manager' } log_bodies($sentry)->@*],
      exited => !!-e "$Dir/exited.$worker",
      stderr => $stderr,
      },
      { logs => ['unwinding'], exited => !!1, stderr => '' };
  };

  # Once its workers are gone, the manager leaves the server's code as well:
  # another QUIT, e.g. from systemd, must not cut short what it sends then
  it 'lets the manager leaving the server send, though told to stop' => sub {
    my $sentry = Sentry::Test::Server->start;
    my ($pid) = start_server($sentry, 1);
    hold_unwinding($pid);
    kill 'QUIT', $pid;
    signal_unwinding($pid, 'QUIT');
    my $stderr = wait_for_stop($pid, 'QUIT');

    is_deeply {
      logs   => log_bodies($sentry),
      exited => !!-e "$Dir/exited.$pid",
      stderr => $stderr,
      },
      { logs => ['manager', 'unwinding'], exited => !!1, stderr => '' };
  };

  # Hypnotoad starts the server before Prefork sets its handlers with
  # local, and handles USR2 (hot deployment) with local as well, e.g. from
  # a deployment that runs while the manager stops
  for my $signal (qw(QUIT USR2)) {
    it "lets the manager of hypnotoad leaving the server send, though sent "
      . $signal => sub {
        my $sentry = Sentry::Test::Server->start;
        my ($pid) = start_hypnotoad($sentry);
        hold_unwinding($pid);
        kill 'QUIT', $pid;
        signal_unwinding($pid, $signal);
        my $stderr = wait_for_stop($pid, 'QUIT');

        is_deeply {
          logs   => log_bodies($sentry),
          exited => !!-e "$Dir/exited.$pid",
          stderr => $stderr,
        },
        { logs => ['manager', 'unwinding'], exited => !!1, stderr => '' };
      };
  }

  it 'lets a worker of hypnotoad whose manager is gone send, though told '
    . 'to stop' => sub {
      my $sentry   = Sentry::Test::Server->start;
      my ($pid)    = start_hypnotoad($sentry);
      my ($worker) = workers($sentry);
      hold_unwinding($worker);
      kill 'KILL', $pid;
      waitpid $pid, 0;
      signal_unwinding($worker, 'QUIT');
      wait_until(sub { -e "$Dir/exited.$worker" || !kill 0, $worker })
      or die "The worker did not exit\n";
      my $stderr = wait_for_stop($pid, 'KILL');

      # The manager may have sent its log before it was killed, or not
      is_deeply {
        logs   => [grep { $_ ne 'manager' } log_bodies($sentry)->@*],
        exited => !!-e "$Dir/exited.$worker",
        stderr => $stderr,
      },
      { logs => ['unwinding'], exited => !!1, stderr => '' };
    };

  # The worker's event is retried in the background for up to 30 seconds,
  # also after the worker left its loop, but its exit waits no longer than
  # shutdown_timeout (5 seconds, see the application): then it is lost
  for my $server (
    ['Mojo::Server::Prefork', sub ($sentry) { start_server($sentry, 1) }],
    ['hypnotoad',             \&start_hypnotoad]) {
    my ($name, $start) = @$server;
    it "stops within shutdown_timeout while Sentry is down ($name)" => sub {
      my $sentry = Sentry::Test::Server->start;
      my ($pid, $url) = $start->($sentry);
      $sentry->stop;
      my $status  = get("$url/die");
      my $started = Time::HiRes::time;
      my $stderr  = stop_server($pid, 'QUIT');

      is_deeply [
        $status,
        Time::HiRes::time - $started < 12,
        [
          $stderr
            =~ /^.*WARNING: Sending event \w+ failed: (Connection refused)/mg
        ],
        !!($stderr =~ /Not all events were sent/)
        ],
        [500, !!1, ['Connection refused'], !!0];
    };
  }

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
