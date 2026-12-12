package Sentry::Internal::Transport::SenderProcess::Frame;
use Sentry::Internal::Base;

use Exporter qw(import);

# The messages between the transport and its sender process: a type byte,
# the length of the payload (32 bit), the payload. Messages travel both
# ways over one socket.

our @EXPORT_OK = qw(
  frame read_frames take_frames
  BATCHED CONFIG DONE ENVELOPE FLUSH FLUSHED READY SESSIONS THROTTLED_FOR
  READ_SOME READ_NOTHING_YET READ_END READ_FAILED
);

# To the sender process: the configuration (first), envelopes, flushes, and
# envelopes of request session counts, which it counts on as they come,
# without queue or acknowledgement.
# Back: ready once it runs, each envelope done (sent or dropped) by its
# number (the first is 1; events go first, see
# Sentry::Internal::Transport::SenderProcess::Main), each flush done, and for how many
# seconds from now it drops envelopes on its own, whenever that changes.
# An envelope whose logs or metrics wait in a batch is batched first, done
# once they are sent: the worker counts them as lost if the sender dies.
# A worker before batching ignores it.
# The sender runs the modules on disk, which may be newer or older than the
# worker's: a message whose meaning changes gets a type of its own ('T'
# carried an epoch).
use constant {
  CONFIG        => 'C',
  ENVELOPE      => 'E',
  FLUSH         => 'F',
  SESSIONS      => 'N',
  READY         => 'R',
  DONE          => 'D',
  BATCHED       => 'B',
  FLUSHED       => 'A',
  THROTTLED_FOR => 'S',
};

use constant _HEADER_LENGTH => 5;
use constant _READ_SIZE     => 65_536;

# What came of reading (see read_frames)
use constant {
  READ_SOME        => 'some',
  READ_NOTHING_YET => 'nothing yet',    # a non-blocking socket has none now
  READ_END         => 'end',            # the other side closed it
  READ_FAILED      => 'failed',         # $! tells why
};

sub frame ($type, $payload = '') {
  return pack 'a1 N/a*', $type, $payload;
}

# Removes the complete messages from the front of $$buffer and returns them
# as [type, payload]
sub take_frames ($buffer) {
  my @frames;
  while (length $$buffer >= _HEADER_LENGTH) {
    my ($type, $length) = unpack 'a1 N', $$buffer;
    last if length $$buffer < _HEADER_LENGTH + $length;
    push @frames, [$type, substr $$buffer, _HEADER_LENGTH, $length];
    substr $$buffer, 0, _HEADER_LENGTH + $length, '';
  }
  return @frames;
}

# Reads from $socket once into $$buffer, again where a signal interrupted
# it, and takes the complete frames out (see take_frames). Returns what
# came of it, then the frames.
sub read_frames ($socket, $buffer) {
  while (1) {
    my $read = sysread $socket, $$buffer, _READ_SIZE, length($$buffer // q{});
    return (READ_SOME, take_frames($buffer)) if $read;
    return READ_END                          if defined $read;
    next                                     if $!{EINTR};
    return $!{EAGAIN} || $!{EWOULDBLOCK} ? READ_NOTHING_YET : READ_FAILED;
  }
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Frame - Internal: messages to and from the sender process

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess>.

=cut
