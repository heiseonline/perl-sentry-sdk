package Sentry::Internal::Transport::SenderProcess::Frame;
use Sentry::Internal::Base;

use Exporter qw(import);

# The messages between the transport and its sender process: a type byte,
# the length of the payload (32 bit), the payload. Messages travel both
# ways over one socket.

our @EXPORT_OK
  = qw(frame take_frames BATCHED CONFIG DONE ENVELOPE FLUSH FLUSHED READY
  SESSIONS THROTTLED_FOR);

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

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Frame - Internal: messages to and from the sender process

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess>.

=cut
