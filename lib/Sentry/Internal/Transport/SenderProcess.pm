package Sentry::Internal::Transport::SenderProcess;
use Sentry::Internal::Base -base;

use Config                                              qw(%Config);
use File::Basename                                      qw(basename);
use File::Spec                                          ();
use IO::Select                                          ();
use List::Util                                          qw(any first min sum0);
use POSIX                                               ();
use Sentry::Internal::Clock                             ();
use Sentry::Internal::JSON                              qw(encode_json);
use Sentry::Internal::Logger                            qw(logger);
use Sentry::Internal::Process                           ();
use Sentry::Internal::Runtime                           ();
use Sentry::Internal::Transport::ClientReports          qw(INTERNAL_SDK_ERROR);
use Sentry::Internal::Transport::Protocol               ();
use Sentry::Internal::Transport::SenderProcess::Batches ();
use Sentry::Internal::Transport::SenderProcess::Frame   qw(
  BATCHED
  CONFIG
  DONE
  ENVELOPE
  FLUSH
  FLUSHED
  frame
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

use constant _READ_SIZE => 65_536;

# Larger socket buffers take bigger envelopes at once (the system may cap
# them, e.g. Linux at twice net.core.wmem_max)
use constant _SOCKET_BUFFER => 4 * 1024 * 1024;

# A sender that ended after it ran is started again at most this often
use constant _RESTART_INTERVAL => 30;

# Where /dev/fd is missing, file descriptors are closed up to this
use constant _MAX_FD       => 65_536;
use constant _EXEC_FAILED  => 127;
use constant _STANDARD_FDS => 3;
use constant _SAFE_PATH    => '/usr/bin:/bin';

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
has config => sub { {} };

# Envelopes handed over and not yet done, at most
has queue_size => 100;

# Called with the sender when a request ends and it has envelopes it lost
# or did not get (see take_lost, take_unsent)
has on_pending => undef;

has _socket     => undef;
has _started_at => undef;         # by Sentry::Internal::Clock::system_monotonic
has _ready      => 0;
has _child      => undef;         # its pid, once ready
has _in         => '';
has _out        => sub { [] };    # messages not (completely) written yet
has _offset     => 0;             # of the first of them written
has _inflight =>
  sub { [] };    # [number, envelope, logs] handed over, oldest first

# Of those, the ones whose logs or metrics wait in the sender's batches,
# with only these: lost if it dies, but no longer in its queue; it sent
# the rest
has _batched => sub { [] };
has _handed  => 0;             # envelopes handed to this sender
has _flushes => 0;
has _flushed => 0;
has _lost    => sub { [] };    # [reason, envelope]

# Until when (monotonic) the sender drops envelopes on its own, as it told.
# A new sender starts unthrottled and tells once it is not.
has _throttled_until => 0;

# Why the sender cannot work in this process
has failed => undef;

# Envelopes it took that no sender got, left to the caller: those not yet
# written when it ended
has _unsent => sub { [] };

# Per process (configuration => sender): a forked child starts senders of
# its own. The parent's sender ends with the parent, not with its children.
my $Senders = Sentry::Internal::Process->per_process(sub { {} },
  sub ($inherited) { $_->_close for values $inherited->%* });

sub is_supported ($class) {
  return $^O ne 'MSWin32' && !!$Config{d_fork};
}

# The sender of this process for $config, made (not started) if missing
sub for_config ($class, $config, %args) {
  my $key = encode_json($config);
  return $Senders->get->{$key} //= $class->new(config => $config, %args);
}

# The one for $config if this process has it
sub existing ($class, $config) {
  return $Senders->get->{ encode_json($config) };
}

# For Sentry::Internal::Transport::Queue, when a request ends: writes what the socket
# did not take at once. A sender found ended leaves its envelopes to
# on_pending: there may be no next event for long.
sub pump_all ($class) {
  for my $sender (grep { $_->_socket } values $Senders->get->%*) {
    $sender->_poll;
    my $on_pending = $sender->on_pending or next;
    $on_pending->($sender) if $sender->_lost->@* || $sender->_unsent->@*;
  }
  return;
}

# For tests: forgets the senders, which end
sub reset_all ($class) {
  $_->_close for values $Senders->get->%*;
  $Senders->clear;
  return;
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
  my @unsent = $self->_unsent->@*;
  $self->_unsent([]);
  return @unsent;
}

# Waits until the sender has sent (or dropped) what it got so far, and its
# client reports, until $deadline (a Sentry::Internal::Deadline). Returns whether it
# has.
sub flush ($self, $deadline) {
  $self->_poll;
  return 1 if !$self->_socket;

  my $flush = $self->_flushes + 1;
  $self->_flushes($flush);
  push $self->_out->@*, frame(FLUSH, $flush);

  while (1) {
    $self->_poll;
    last if $self->_flushed >= $flush;
    my $socket = $self->_socket or last;
    last if $deadline->has_passed;

    my $select = IO::Select->new($socket);
    IO::Select->select($select, $self->_out->@* ? $select : undef,
      undef, $deadline->remaining);
  }
  return $self->_flushed >= $flush;
}

# The sender ends once it has sent what it got (e.g. before a server forks
# its workers). What it could not get yet is left to the caller.
sub stop ($self) {
  $self->_poll;
  return if !$self->_socket;
  $self->_ended('stopped', 1);

  # Not ended unexpectedly: the next envelope starts a new one at once
  $self->_started_at(undef);
  return;
}

sub _start ($self) {
  my ($mine, $theirs);
  if (!socketpair($mine, $theirs, AF_UNIX, SOCK_STREAM, PF_UNSPEC)) {
    return $self->_fail("Cannot create a socket: $!");
  }
  setsockopt($mine,   SOL_SOCKET, SO_SNDBUF, _SOCKET_BUFFER);
  setsockopt($theirs, SOL_SOCKET, SO_RCVBUF, _SOCKET_BUFFER);

  my $perl    = _perl() // return $self->_fail('No perl to run found');
  my @command = _command($perl);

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
  return $self->_fail("Cannot fork: $!")                if !defined $pid;
  _run_detached($mine, $theirs, $worker_mask, @command) if !$pid;

  waitpid $pid, 0;
  undef $theirs;
  $mine->blocking(0);

  $self->_socket($mine)
    ->_started_at(Sentry::Internal::Clock::system_monotonic());
  $self->_ready(0)->_child(undef)->_in('');
  $self->_handed(0)->_throttled_until(0);
  $self->_out([frame(CONFIG, encode_json($self->config))])->_offset(0);
  logger->log("Started the sender process for $$", __PACKAGE__);
  return 1;
}

# In the first child, which exits at once, so that its child, the sender,
# is reparented to init. Never returns.
sub _run_detached ($mine, $theirs, $worker_mask, @command) {
  my $pid = fork;
  POSIX::_exit(defined $pid ? 0 : 1) if !defined $pid || $pid;

  # Whatever dies here must not return into the worker's code: this copy
  # would serve its request a second time
  eval { _exec($mine, $theirs, $worker_mask, @command); 1 }
    or POSIX::_exit(_EXEC_FAILED);
  POSIX::_exit(_EXEC_FAILED);
}

sub _exec ($mine, $theirs, $worker_mask, @command) {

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

  local %ENV = _environment();
  exec { $command[0] } @command or die "exec: $!\n";
}

# The worker's perl and @INC, with its taint mode, which perl only takes
# from its command line. Relative directories are meant as of the SDK's
# loading: the worker may have changed its directory since.
sub _command ($perl) {
  my $directory = Sentry::Internal::Runtime->load_directory;
  return (
    $perl,
    (${^TAINT} ? (${^TAINT} > 0 ? '-T' : '-t') : ()),
    (map { '-I' . _untainted(_absolute($_, $directory)) } grep { !ref } @INC),
    '-MSentry::Internal::Transport::SenderProcess::Main',
    '-e',
    'Sentry::Internal::Transport::SenderProcess::Main->run(@ARGV)',
    $$,
  );
}

# Relative to $directory; unknown (e.g. removed), as perl itself would
# read it
sub _absolute ($path, $directory) {
  return defined $directory ? File::Spec->rel2abs($path, $directory) : $path;
}

# Taint mode: what the command consists of is the worker's own perl and
# @INC, not input
sub _untainted ($value) {
  return $value =~ /\A(.*)\z/s ? $1 : $value;
}

sub _exit_unless ($ok) {
  POSIX::_exit(_EXEC_FAILED) if !$ok;
  return;
}

# Absolute, for taint mode and the worker's changing directory. mod_perl's
# $^X is the web server. perlpath, where perl was configured to be
# installed, is no more than a fallback: a relocated perl lacks it.
sub _perl () {
  for my $perl (_running_perl(), $Config{perlpath}) {
    next if !defined $perl || basename($perl) !~ /perl/i;
    my ($path) = $perl =~ m{\A(/[^\0]+)\z} or next;
    return $path if -x $path;
  }
  return undef;
}

# Some systems leave $^X to argv[0]: relative to the directory the process
# started in (taken to be the SDK's), or a name the shell found in PATH.
# Under taint mode, PATH is the environment's, not to be trusted.
sub _running_perl () {
  return $^X if File::Spec->file_name_is_absolute($^X);
  return _absolute($^X, Sentry::Internal::Runtime->load_directory)
    if $^X =~ m{/};
  return undef if ${^TAINT};
  return
    first { -f && -x }
    map { File::Spec->catfile($_, $^X) }
    grep { File::Spec->file_name_is_absolute($_) } File::Spec->path;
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

# Without what describes a request (CGI, FastCGI): its headers, HTTP_PROXY
# among them. The proxy is part of the configuration. Without PERL5OPT,
# whose modules (e.g. Sentry::SDK::Auto, setting up the whole SDK) are the
# worker's business. The rest is kept, e.g. what TLS libraries read. Under
# taint mode, what perl refuses to exec with: the sender looks up no
# program.
sub _environment () {
  my %environment = map { ($_ => $ENV{$_}) } grep {
    !/\A(?:HTTP_|CONTENT_|REQUEST_|REMOTE_|SERVER_|SCRIPT_|PATH_INFO|PATH_TRANSLATED|QUERY_STRING|GATEWAY_INTERFACE|AUTH_TYPE|DOCUMENT_|HTTPS|FCGI_|MOD_PERL)/
      && !/_proxy\z/i
      && $_ ne 'PERL5OPT'
  } keys %ENV;
  if (${^TAINT}) {
    delete @environment{qw(IFS CDPATH ENV BASH_ENV)};
    $environment{PATH} = _SAFE_PATH;
  }
  return %environment;
}

sub _fail ($self, $reason) {
  logger->warn("$reason; sending without sender process", __PACKAGE__);
  $self->failed($reason);
  return 0;
}

# What the sender tells, by message type
use constant _HEARD => {
  READY()   => sub ($self, $pid) { $self->_ready(1)->_child($pid) },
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
  my $ended;
  while (1) {
    my $read = sysread $socket, my $chunk, _READ_SIZE;
    if (!defined $read) {
      next if $!{EINTR};
      last if $!{EAGAIN} || $!{EWOULDBLOCK};
      $ended = "reading failed: $!";
      last;
    }
    if (!$read) {
      $ended = 'it ended';
      last;
    }
    $self->{_in} .= $chunk;
  }

  # Also what it told before it ended
  for my $frame (take_frames(\$self->{_in})) {
    my ($type, $payload) = $frame->@*;
    my $heard = _HEARD->{$type} or next;
    $self->$heard($payload);
  }
  return $self->_ended($ended) if defined $ended;
  $self->_write;
  return;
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
# (e.g. perl cannot load the SDK): the caller sends what it had. Else the
# caller sends what it did not get, its last envelopes, whose frames are not
# (completely) written. What it got, it sent unless it ended unexpectedly:
# possibly not, but sending again could send twice; what it batched it
# had not sent. A new one starts with
# the next envelope (see _RESTART_INTERVAL).
sub _ended ($self, $why, $stopped = 0) {
  $self->_close;
  my @inflight  = map  { $_->[1] } $self->_inflight->@*;
  my @batched   = map  { $_->[1] } $self->_batched->@*;
  my $unwritten = grep { substr($_, 0, 1) eq ENVELOPE } $self->_out->@*;
  $self->_inflight([])->_batched([]);
  $self->_out([])->_offset(0);
  $self->_in('')->_flushed($self->_flushes);

  if (!$self->_ready && !$stopped) {
    $self->_fail("The sender process could not start ($why)");
    push $self->_unsent->@*, @inflight;
    return;
  }
  my @got = splice @inflight, 0, @inflight - $unwritten;
  push $self->_unsent->@*, @inflight;
  return if $stopped;

  logger->warn("The sender process ended ($why)", __PACKAGE__);
  push $self->_lost->@*, map { [INTERNAL_SDK_ERROR, $_] } @batched, @got;
  return;
}

# Dropping the last reference closes it
sub _close ($self) {
  $self->_socket(undef);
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

=cut
