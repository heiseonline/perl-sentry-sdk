package Local::SenderMain;
use Sentry::Internal::Base -base;

use IO::Select                                        ();
use POSIX                                             ();
use Sentry::Internal::Transport::SenderProcess::Frame qw(take_frames);
use Sentry::Internal::Transport::SenderProcess::Main;
use Socket      qw(AF_UNIX PF_UNSPEC SOCK_STREAM);
use Time::HiRes ();

# The sender process (Sentry::Internal::Transport::SenderProcess::Main) in
# a child, spoken to frame by frame as its worker does

has 'worker';    # the worker's end of the socket
has 'pid';
has 'stderr';    # what the sender logs
has in   => (default => '');
has told => (is      => 'lazy', default => sub { [] });    # [type, payload]

# Runs the sender in a child, which runs $before first (e.g. to make
# sending fail)
sub start ($class, $before = undef) {
  socketpair my $worker, my $theirs, AF_UNIX, SOCK_STREAM, PF_UNSPEC
    or die "socketpair: $!";
  pipe my $stderr, my $their_stderr or die "pipe: $!";
  my $pid = fork // die "fork: $!";
  if (!$pid) {
    close $worker;
    close $stderr;
    open STDIN,  '<&', $theirs       or POSIX::_exit(1);
    open STDERR, '>&', $their_stderr or POSIX::_exit(1);
    $before->() if $before;
    Sentry::Internal::Transport::SenderProcess::Main->run;
    POSIX::_exit(0);
  }
  close $theirs;
  close $their_stderr;
  return $class->new(worker => $worker, pid => $pid, stderr => $stderr);
}

sub write_frames ($self, @frames) {
  my $bytes = join '', @frames;
  syswrite($self->worker, $bytes) == length $bytes or die "syswrite: $!";
  return $self;
}

# Byte by byte, pausing now and then: the sender gets frames in pieces
sub dribble_frames ($self, @frames) {
  my $bytes = join '', @frames;
  for my $index (0 .. length($bytes) - 1) {
    syswrite($self->worker, substr $bytes, $index, 1) or die "syswrite: $!";
    Time::HiRes::sleep(0.001) if $index % 7 == 0;
  }
  return $self;
}

# Waits until the sender told $type with $payload
sub wait_for ($self, $type, $payload) {
  my $until = time + 10;
  $self->_read(1)
    until grep { $_->[0] eq $type && $_->[1] eq $payload } $self->told->@*
    or time > $until;
  return $self;
}

# Ends the socket; returns what the sender told and what it logged once
# it ended
sub end ($self) {
  shutdown $self->worker, 1;
  return $self->_finish;
}

# Closes the socket without reading what the sender told
sub abandon ($self) {
  close $self->worker;
  return $self->_finish;
}

sub _finish ($self) {
  waitpid $self->pid, 0;
  1 while $self->worker->opened && $self->_read(0);
  my $stderr = $self->stderr;
  local $/;
  return ([$self->told->@*], scalar <$stderr>);
}

sub _read ($self, $wait) {
  IO::Select->new($self->worker)->can_read($wait) or return !!0;
  sysread($self->worker, my $chunk, 65_536)       or return !!0;
  $self->{in} .= $chunk;
  push $self->told->@*, take_frames(\$self->{in});
  return !!1;
}

1;
