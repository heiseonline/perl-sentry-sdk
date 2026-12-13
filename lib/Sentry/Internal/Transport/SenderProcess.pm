package Sentry::Internal::Transport::SenderProcess;
use Sentry::Internal::Base -base;

use Config                                              qw(%Config);
use IO::Select                                          ();
use List::Util                                          qw(any min sum0);
use POSIX                                               ();
use Sentry::Internal::Clock                             ();
use Sentry::Internal::Deadline                          ();
use Sentry::Internal::Logger                            qw(logger);
use Sentry::Internal::Transport::ClientReports          qw(INTERNAL_SDK_ERROR);
use Sentry::Envelope                                    ();
use Sentry::Internal::Transport::Protocol               ();
use Sentry::Internal::Transport::SenderProcess::Batches ();
## no perlimports
use Sentry::Internal::Transport::SenderProcess::Command ();    # see command
## use perlimports
use Sentry::Internal::Transport::SenderProcess::Stopped ();
use Sentry::Internal::Transport::SenderProcess::Frame   qw(
  BATCHED
  CONFIG
  config_payload
  declined_because
  DONE
  ENVELOPE
  FLUSH
  FLUSHED
  frame
  parse_ready
  READ_END
  read_frames
  READ_NOTHING_YET
  READ_SOME
  READY
  SESSIONS
  take_frames
  THROTTLED_FOR
);
use Socket qw(AF_UNIX PF_UNSPEC SO_RCVBUF SO_SNDBUF SOCK_STREAM SOL_SOCKET);

# Spec: foundations/transport/#background-sending. A process serving
# requests hands its envelopes to a sender process of its own and returns
# at once.
# The sender posts them (Sentry::Internal::Transport::SenderProcess::Main), so
# neither the response nor the worker waits for Sentry.
#
# The sender is a fresh perl (fork and exec), not a fork of the worker: a
# forked copy would keep the worker's memory as it was, which the worker
# changes page by page, so in the end each worker would count twice. Forked
# twice, it is no child of the worker: no zombie, and the application's
# wait() never sees it. It ends when its socket does, i.e. with the worker.

# Larger socket buffers take bigger envelopes at once (the system may cap
# them, e.g. Linux at twice net.core.wmem_max)
use constant _SOCKET_BUFFER => 4 * 1024 * 1024;

# A sender that ended after it ran is started again at most this often
use constant _RESTART_INTERVAL => 30;

# Where /dev/fd is missing, file descriptors are closed up to this
use constant _MAX_FD       => 65_536;
use constant _EXEC_FAILED  => 127;
use constant _STANDARD_FDS => 3;

# Servers signal their process group (systemd, Apache) or terminal (Ctrl-C)
# to stop: the sender ends with its socket, after sending what it got.
# Ignored from the fork on: a fresh perl takes a moment to compile, and
# killed meanwhile, the sender would lose what the worker handed over.
use constant _IGNORED_SIGNALS => {
  HUP  => POSIX::SIGHUP(),
  INT  => POSIX::SIGINT(),
  PIPE => POSIX::SIGPIPE(),
  QUIT => POSIX::SIGQUIT(),
  TERM => POSIX::SIGTERM(),
  USR1 => POSIX::SIGUSR1(),
  USR2 => POSIX::SIGUSR2(),
};

# What the sender needs to send (see Sentry::Transport::Http)
has config => (is => 'lazy', default => sub { {} });

# Envelopes handed over and not yet done, at most
has queue_size => (default => 100);

# How it starts the sender process: Sentry::Internal::Transport::SenderProcess::Command
# or a subclass
has command =>
  (default => 'Sentry::Internal::Transport::SenderProcess::Command');

has _socket => (is => 'rw');

# By Sentry::Internal::Clock::system_monotonic
has _started_at => (is => 'rw');
has _ready      => (is => 'rw', default => 0);
has _child      => (is => 'rw');                  # its pid, once ready
has _in         => (is => 'rw', default => '');

# Messages not (completely) written yet, and the offset of the first
has _out    => (is => 'rw', default => sub { [] });
has _offset => (is => 'rw', default => 0);

# [number, envelope, logs] handed over, oldest first
has _inflight => (is => 'rw', default => sub { [] });

# Of those, the ones whose logs or metrics wait in the sender's batches,
# with only these: lost if it dies, but no longer in its queue; it sent
# the rest
has _batched => (is => 'rw', default => sub { [] });

# Envelopes of session counts handed over before the sender was ready,
# which it took as it read them: lost if it declines
has _early_sessions => (is => 'rw', default => sub { [] });
has _handed  => (is => 'rw', default => 0);    # envelopes handed to this sender
has _flushes => (is => 'rw', default => 0);
has _flushed => (is => 'rw', default => 0);
has _lost    => (is => 'rw', default => sub { [] });    # [reason, envelope]

# Until when (monotonic) the sender drops envelopes on its own, as it told.
# A new sender starts unthrottled and tells once it is not.
has _throttled_until => (is => 'rw', default => 0);

# Why the sender cannot work in this process
has failed => (is => 'rw');

# Envelopes it took that no sender got, left to the caller: those not yet
# written when it ended
has _unsent => (is => 'rw', default => sub { [] });

# Senders stopped before they told whether they take what they got
# (Sentry::Internal::Transport::SenderProcess::Stopped)
has _stopped => (is => 'rw', default => sub { [] });

sub is_supported ($class) {
  return $^O ne 'MSWin32' && !!$Config{d_fork};
}

# Writes what the socket did not take at once (see
# Sentry::Internal::Transport::SenderHost). Returns whether the sender left
# envelopes to the caller (see take_lost, take_unsent).
sub pump ($self) {
  $self->_hear_stopped;
  $self->_poll;
  return !!($self->_lost->@* || $self->_unsent->@*);
}

# Like a delivery (see Sentry::Internal::Transport::Delivery), for envelopes: returns
# true if it took the envelope. False if not: if still usable, its queue
# is full, else the caller sends the envelope itself.
sub send ($self, $envelope) {
  $self->_poll;
  return !!0 if !$self->is_usable;
  return !!0 if !$self->_socket && !$self->_start;
  return !!0 if $self->_inflight->@* >= $self->queue_size;

  my $number = $self->_handed + 1;
  $self->_handed($number);
  push $self->_inflight->@*,
    [
      $number, $envelope,
      Sentry::Internal::Transport::Protocol->logs_in($envelope)
    ];
  push $self->_out->@*, frame(ENVELOPE, $envelope->serialize);
  $self->_write;
  return !!1;
}

# An envelope of request session counts only, which the sender counts on
# (see Sentry::Internal::Transport::SenderProcess::Main): not queued, so it neither
# waits behind envelopes being sent nor takes their place. Returns whether
# it took it.
sub send_sessions ($self, $envelope) {
  $self->_poll;
  return !!0 if !$self->is_usable;
  return !!0 if !$self->_socket && !$self->_start;
  push $self->_early_sessions->@*, $envelope if !$self->_ready;
  push $self->_out->@*, frame(SESSIONS, $envelope->serialize);
  $self->_write;
  return !!1;
}

# The logs in the envelopes handed over and not yet done, also those the
# sender holds in its batch
sub logs ($self) {
  $self->_poll;
  return sum0 map { $_->[2] } $self->_inflight->@*, $self->_batched->@*;
}

# Whether it takes envelopes now. One that ended unexpectedly is started
# again at most every _RESTART_INTERVAL seconds; until then, the caller
# sends.
sub is_usable ($self) {
  return !!0 if $self->failed;
  return !!1 if $self->_socket;
  return !defined $self->_started_at
    || Sentry::Internal::Clock::system_monotonic()
    >= $self->_started_at + _RESTART_INTERVAL;
}

sub is_running ($self) {
  $self->_poll;
  return !!$self->_socket;
}

# For tests: the sender's process id, once it told it is ready
sub pid ($self) {
  $self->_poll;
  return $self->_child;
}

# For tests: how many envelopes it handed over are not done yet, those
# whose logs or metrics wait in the sender's batches included
sub pending ($self) {
  $self->_poll;
  return $self->_inflight->@* + $self->_batched->@*;
}

# For tests: waits up to $timeout seconds until the sender tells something
# or ends, which is left to be read. Returns whether it did.
sub wait_readable ($self, $timeout) {
  my $socket = $self->_socket or return !!0;
  return !!IO::Select->new($socket)->can_read($timeout);
}

# Spec: telemetry/traces/backpressure/#conditions. Whether the sender keeps
# up with the envelopes it gets (its queue is not full, the socket takes
# more) and sends them (no rate limit or backoff, as it told). One that is
# not running leaves the sending to the caller.
sub is_healthy ($self) {
  $self->_poll;
  return !!1 if !$self->_socket;
  return
       $self->_inflight->@* < $self->queue_size
    && !$self->_out->@*
    && $self->_throttled_until <= Sentry::Internal::Clock::monotonic();
}

# What the caller has to record as lost: [reason, envelope]
sub take_lost ($self) {
  my @lost = $self->_lost->@*;
  $self->_lost([]);
  return @lost;
}

# The envelopes no sender got, for the caller to send
sub take_unsent ($self) {
  $self->_hear_stopped;
  my @unsent = $self->_unsent->@*;
  $self->_unsent([]);
  return @unsent;
}

# Waits until the sender has sent (or dropped) what it got so far, and its
# client reports, and senders stopped before they were ready told whether
# they take what they got, until $deadline (a Sentry::Internal::Deadline).
# Returns whether all have.
sub flush ($self, $deadline) {
  $self->_poll;
  my $flush = $self->_flushes;
  if ($self->_socket) {
    $self->_flushes(++$flush);
    push $self->_out->@*, frame(FLUSH, $flush);
  }

  # A socket that ended counts its flushes done (see _forget)
  while (1) {
    $self->_hear_stopped;
    $self->_poll;
    my $socket  = $self->_flushed < $flush ? $self->_socket : undef;
    my @waiting = ((map { $_->socket } $self->_stopped->@*), $socket // ());
    last if !@waiting || $deadline->has_passed;

    IO::Select->select(
      IO::Select->new(@waiting),
      $socket && $self->_out->@* ? IO::Select->new($socket) : undef,
      undef, $deadline->remaining
    );
  }
  return !$self->_stopped->@* && $self->_flushed >= $flush;
}

# The sender ends once it has sent what it got (e.g. before a server forks
# its workers). What it could not get yet is left to the caller, and what
# it got if it declines: it is ready or declines within shutdown_timeout,
# else it tells later (see _hear_stopped).
sub stop ($self) {
  $self->_poll;
  $self->_await_ready(
    Sentry::Internal::Deadline->after($self->config->{shutdown_timeout} // 0))
    if !$self->_ready;
  return if !$self->_socket;
  $self->_ended('stopped', 1);

  # Not ended unexpectedly: the next envelope starts a new one at once
  $self->_started_at(undef);
  return;
}

# Leaves to the caller what those that declined got
# As one that declines or ends before it is ready in time (see _give_up),
# unless another runs already: it would on the modules on disk, too
sub _hear_stopped ($self) {
  my $stopped = $self->_stopped;
  return if !$stopped->@*;
  my @silent;
  for my $sender ($stopped->@*) {
    if (!$sender->hear) { push @silent, $sender; next }
    my $why = $sender->left_because // next;
    push $self->_unsent->@*, $sender->got->@*;
    if (!$self->_socket) {
      $self->_fail($why);
      next;
    }
    logger->warn("$why; sending what it got without it", __PACKAGE__);
  }
  $self->_stopped(\@silent);
  return;
}

sub _await_ready ($self, $deadline) {
  while (my $socket = $self->_socket) {
    last if $self->_ready || $deadline->has_passed;
    my $select = IO::Select->new($socket);
    IO::Select->select($select, $self->_out->@* ? $select : undef,
      undef, $deadline->remaining);
    $self->_poll;
  }
  return;
}

# Started whenever an event is due, maybe from no call of the application:
# its fork and waitpid leave the application's $! and $? alone
sub _start ($self) {
  local ($!, $?);    ## no critic (Variables::RequireInitializationForLocalVars)
  my ($mine, $theirs);
  if (!socketpair($mine, $theirs, AF_UNIX, SOCK_STREAM, PF_UNSPEC)) {
    return $self->_fail("Cannot create a socket: $!");
  }
  setsockopt($mine,   SOL_SOCKET, SO_SNDBUF, _SOCKET_BUFFER);
  setsockopt($theirs, SOL_SOCKET, SO_RCVBUF, _SOCKET_BUFFER);

  my $perl = $self->command->perl
    // return $self->_fail('No perl to run found');
  my @command     = $self->command->argv($perl);
  my %environment = $self->command->environment;

  # With CHLD ignored (as daemons do), waitpid would wait for all children
  local $SIG{CHLD} = 'DEFAULT';

  # Blocked until the child ignores them (see _exec)
  my $worker_mask = POSIX::SigSet->new;
  POSIX::sigprocmask(POSIX::SIG_BLOCK(),
    POSIX::SigSet->new(values _IGNORED_SIGNALS->%*), $worker_mask)
    or return $self->_fail("Cannot block signals: $!");
  my $pid = fork;
  POSIX::sigprocmask(POSIX::SIG_SETMASK(), $worker_mask)
    if !defined $pid || $pid;
  return $self->_fail("Cannot fork: $!") if !defined $pid;
  _run_detached($mine, $theirs, $worker_mask, \%environment, @command) if !$pid;

  waitpid $pid, 0;
  undef $theirs;
  $mine->blocking(0);

  $self->_socket($mine)
    ->_started_at(Sentry::Internal::Clock::system_monotonic());
  $self->_ready(0)->_child(undef)->_in('');
  $self->_handed(0)->_throttled_until(0)->_early_sessions([]);
  $self->_out([frame(CONFIG, config_payload($self->config))])->_offset(0);
  logger->log("Started the sender process for $$", __PACKAGE__);
  return 1;
}

# In the first child, which exits at once, so that its child, the sender,
# is reparented to init. Never returns.
sub _run_detached ($mine, $theirs, $worker_mask, $environment, @command) {
  my $pid = fork;
  POSIX::_exit(defined $pid ? 0 : 1) if !defined $pid || $pid;

  # Whatever dies here must not return into the worker's code: this copy
  # would serve its request a second time
  eval { _exec($mine, $theirs, $worker_mask, $environment, @command); 1 }
    or POSIX::_exit(_EXEC_FAILED);
  POSIX::_exit(_EXEC_FAILED);
}

sub _exec ($mine, $theirs, $worker_mask, $environment, @command) {

  # Until exec, a signal must not run a handler of the worker. Ignored
  # ones stay ignored in the program exec runs.
  ## no critic (Variables::RequireLocalizedPunctuationVars)
  $SIG{$_} = 'DEFAULT' for grep { $_ ne 'ZERO' } keys %SIG;
  $SIG{$_} = 'IGNORE'  for keys _IGNORED_SIGNALS->%*;
  ## use critic
  POSIX::sigprocmask(POSIX::SIG_SETMASK(), $worker_mask);

  # The socket becomes STDIN; the server's (e.g. FastCGI's listening
  # socket) must not stay open, nor STDOUT (CGI's response)
  my $null = POSIX::open('/dev/null', POSIX::O_RDWR());
  my $fd   = fileno $theirs;
  _exit_unless(defined $null);
  _exit_unless($fd == 0 || defined POSIX::dup2($fd, 0));
  _exit_unless(defined POSIX::dup2($null, 1));
  _exit_unless(defined POSIX::dup2($null, 2))
    if any { $_ == 2 } fileno($mine), $fd;
  POSIX::close($_) for grep { $_ > 2 } _open_fds();

  local %ENV = $environment->%*;
  exec { $command[0] } @command or die "exec: $!\n";
}

sub _exit_unless ($ok) {
  POSIX::_exit(_EXEC_FAILED) if !$ok;
  return;
}

sub _open_fds () {
  for my $dir ('/proc/self/fd', '/dev/fd') {
    opendir my $dh, $dir or next;
    my @fds = grep {/\A\d+\z/} readdir $dh;
    closedir $dh;

    # FreeBSD's /dev/fd without fdescfs lists 0 to 2 only
    return @fds if @fds > _STANDARD_FDS;
  }
  my $max = POSIX::sysconf(POSIX::_SC_OPEN_MAX()) // _MAX_FD;
  return 0 .. min($max, _MAX_FD) - 1;
}

sub _fail ($self, $reason) {
  logger->warn("$reason; sending without sender process", __PACKAGE__);
  $self->failed($reason);
  return 0;
}

# What the sender tells, by message type
use constant _HEARD => {
  READY()   => sub ($self, $payload) { $self->_greet(parse_ready($payload)) },
  DONE()    => sub ($self, $number) { $self->_done($number) },
  BATCHED() => sub ($self, $number) { $self->_batch($number) },
  FLUSHED() => sub ($self, $flush) { $self->_flushed($flush) },

  # In seconds from now: the clocks of the two processes need not agree
  # (e.g. a test froze the worker's)
  THROTTLED_FOR() => sub ($self, $seconds) {
    $self->_throttled_until(Sentry::Internal::Clock::monotonic() + $seconds);
  },
};

# Reads the sender's messages and writes what is pending
sub _poll ($self) {
  my $socket = $self->_socket or return;
  my ($ended, @frames);
  while (1) {
    my ($read, @read) = read_frames($socket, \$self->{_in});
    push @frames, @read;
    next if $read eq READ_SOME;
    last if $read eq READ_NOTHING_YET;
    $ended = $read eq READ_END ? 'it ended' : "reading failed: $!";
    last;
  }

  # Also what it told before it ended, unless given up meanwhile
  for my $frame (@frames) {
    last if !$self->_socket;
    my ($type, $payload) = $frame->@*;
    my $heard = _HEARD->{$type} or next;
    $self->$heard($payload);
  }
  return                       if !$self->_socket;
  return $self->_ended($ended) if defined $ended;
  $self->_write;
  return;
}

# Ready in a protocol of this process, or declining it for sharing none
sub _greet ($self, $ready) {
  my $declined = declined_because($ready);
  return $self->_give_up($declined) if defined $declined;
  return $self->_ready(1)->_child($ready->{pid})->_early_sessions([]);
}

sub _done ($self, $number) {
  $self->_inflight([grep { $_->[0] != $number } $self->_inflight->@*]);
  $self->_batched([grep { $_->[0] != $number } $self->_batched->@*]);
  return;
}

sub _batch ($self, $number) {
  my @inflight = $self->_inflight->@*;
  push $self->_batched->@*, map { [
    $number,
    Sentry::Internal::Transport::SenderProcess::Batches->batched_of($_->[1]),
    $_->[2]
  ] } grep { $_->[0] == $number } @inflight;
  $self->_inflight([grep { $_->[0] != $number } @inflight]);
  return;
}

sub _write ($self) {
  my $socket = $self->_socket or return;
  my $out    = $self->_out;

  # A sender that ended must not end the process
  local $SIG{PIPE} = 'IGNORE';
  while ($out->@*) {
    my $offset  = $self->_offset;
    my $written = syswrite $socket, $out->[0], length($out->[0]) - $offset,
      $offset;
    if (!defined $written) {
      next if $!{EINTR};
      last if $!{EAGAIN} || $!{EWOULDBLOCK};
      return $self->_ended("writing failed: $!");
    }
    if ($offset + $written < length $out->[0]) {
      $self->_offset($offset + $written);
      next;
    }
    shift $out->@*;
    $self->_offset(0);
  }
  return;
}

# Ending unexpectedly before it was ready, the sender cannot work here
# (e.g. perl cannot load the SDK). Else the caller sends what it did not
# get, its last envelopes, whose frames are not (completely) written. What
# it got, it sent unless it ended unexpectedly: possibly not, but sending
# again could send twice; what it batched it had not sent. Stopped before
# it was ready, it tells later whether it takes what it got. A new one
# starts with the next envelope (see _RESTART_INTERVAL).
sub _ended ($self, $why, $stopped = 0) {
  return $self->_give_up("The sender process could not start ($why)")
    if !$self->_ready && !$stopped;
  my $socket    = $self->_socket;
  my @inflight  = map { $_->[1] } $self->_inflight->@*;
  my @batched   = map { $_->[1] } $self->_batched->@*;
  my @early     = $self->_early_sessions->@*;
  my $unwritten = grep { substr($_, 0, 1) eq ENVELOPE } $self->_out->@*;
  my @sessions  = $self->_unwritten_sessions;
  $self->_early_sessions([]);
  $self->_forget;

  my @got = splice @inflight, 0, @inflight - $unwritten;
  push $self->_unsent->@*, @inflight, @sessions;
  if ($stopped && !$self->_ready) {
    push @got, splice @early, 0, @early - @sessions;
    push $self->_stopped->@*,
      Sentry::Internal::Transport::SenderProcess::Stopped->after_stop($socket,
        @got)
      if @got;
  }
  return if $stopped;

  logger->warn("The sender process ended ($why)", __PACKAGE__);
  push $self->_lost->@*, map { [INTERNAL_SDK_ERROR, $_] } @batched, @got;
  return;
}

# The envelopes of session counts whose frames it did not (completely)
# write: kept as frames only, as the sender takes the others as it reads
# them
sub _unwritten_sessions ($self) {
  my $frames = join '', grep { substr($_, 0, 1) eq SESSIONS } $self->_out->@*;
  return map { Sentry::Envelope->parse($_->[1]) } take_frames(\$frames);
}

# Not ready, the sender handled nothing: the caller sends what it had, also
# from now on
sub _give_up ($self, $reason) {
  my @inflight
    = ((map { $_->[1] } $self->_inflight->@*), $self->_early_sessions->@*);
  $self->_early_sessions([]);
  $self->_forget;
  $self->_fail($reason);
  push $self->_unsent->@*, @inflight;
  return;
}

# Lets go of the socket, forgetting what was handed over and told
sub _forget ($self) {
  $self->_socket(undef);
  $self->_inflight([])->_batched([]);
  $self->_out([])->_offset(0);
  $self->_in('')->_flushed($self->_flushes);
  return;
}

# Lets go of the sockets without telling the senders, e.g. in a forked
# child, whose parent's senders they are. Dropping the last reference
# closes them.
sub detach ($self) {
  $self->_socket(undef)->_stopped([]);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess - Internal: sends envelopes in a process of its own

=head1 DESCRIPTION

Internal sender of L<Sentry::Transport::Http> for processes serving many
requests: hands envelopes to a sender process through a socket and returns
at once. See L<Sentry::SDK/"SENDING">.

=head1 FOR TESTS

=head2 command

  my $sender = Sentry::Internal::Transport::SenderProcess->new(
    command => 'My::Command');

How it starts the sender process: a subclass of
L<Sentry::Internal::Transport::SenderProcess::Command>, e.g. one that finds
no perl.

=head2 pid

  my $pid = $sender->pid;

The process id of the sender process, once it told it is ready.

=head2 pending

  my $count = $sender->pending;

How many envelopes it handed over are not done yet, those whose logs or
metrics wait in the sender's batches included.

=head2 wait_readable

  my $told = $sender->wait_readable($seconds);

Waits until the sender process tells something or ends, leaving it to be
read; returns whether it did in time.

=cut
