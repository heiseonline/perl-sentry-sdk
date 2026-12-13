package Sentry::Internal::Transport::SenderProcess::Frame;
use Sentry::Internal::Base;

use Exporter               qw(import);
use List::Util             qw(max min);
use Sentry::Internal::JSON qw(decode_json encode_json);

# The messages between the transport and its sender process: a type byte,
# the length of the payload (32 bit), the payload. Messages travel both
# ways over one socket.

our @EXPORT_OK = qw(
  frame read_frames take_frames
  BATCHED CONFIG DONE ENVELOPE FLUSH FLUSHED READY SESSIONS THROTTLED_FOR
  READ_SOME READ_NOTHING_YET READ_END READ_FAILED
  OLDEST_PROTOCOL NEWEST_PROTOCOL agreed_protocol
  config_payload parse_config ready_payload parse_ready declined_because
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

# The sender runs the modules on disk, which an upgrade may have made newer
# or older than its worker's. The configuration names the versions of this
# protocol the worker speaks, ready the one the sender agreed on; a sender
# that shares none with its worker declines and handles nothing, and the
# worker sends itself. A change to what a message means or holds is a new
# NEWEST_PROTOCOL, except for what the worker writes before it is ready
# (configuration, envelopes, sessions, flushes): it does not know the
# version yet, so these stay as they are in every version. Version 0 is the one before versions: its worker names
# none, its sender tells its pid only and handles envelopes before the
# worker could decline it. A worker that no longer speaks 0 must not send
# again what such a sender got.
use constant { OLDEST_PROTOCOL => 0, NEWEST_PROTOCOL => 1, };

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

# The newest protocol of both sides, given as [oldest, newest] each; undef
# if they share none
sub agreed_protocol ($ours, $theirs) {
  my $newest = min($ours->[1], $theirs->[1]);
  return $newest >= max($ours->[0], $theirs->[0]) ? $newest : undef;
}

# What the worker configures its sender with: the configuration of its
# transport and the protocols it speaks
sub config_payload ($config) {
  return encode_json(
    { $config->%*, protocols => [OLDEST_PROTOCOL, NEWEST_PROTOCOL] });
}

# The configuration and the protocols of the worker
sub parse_config ($payload) {
  my $config    = decode_json($payload);
  my $protocols = delete $config->{protocols} // [0, 0];
  return ($config, $protocols);
}

# The sender's pid, the protocol it agreed on (undef: it declines), and
# those it speaks
sub ready_payload ($pid, $protocol, $oldest, $newest) {
  return "$pid" if defined $protocol && $protocol == 0;
  return encode_json({
    pid       => 0+ $pid,
    protocols => [$oldest, $newest],
    defined $protocol ? (protocol => $protocol) : (),
  });
}

# One it cannot read (of a later version?) agrees on none
sub parse_ready ($payload) {
  return { pid => $payload, protocol => 0, protocols => [0, 0] }
    if $payload =~ /\A\d+\z/;
  my $ready = eval { decode_json($payload) };
  return ref $ready eq 'HASH' ? $ready : {};
}

# Why the sender declines this worker, as parse_ready tells: undef if it
# agreed on a protocol of this worker
sub declined_because ($ready) {
  my $protocol = $ready->{protocol};
  return undef
    if defined $protocol
    && $protocol >= OLDEST_PROTOCOL
    && $protocol <= NEWEST_PROTOCOL;
  my $theirs = join ' to ', ($ready->{protocols} // [])->@*;
  return "The sender process speaks protocols @{[$theirs || 'unknown']}, this"
    . " process @{[OLDEST_PROTOCOL]} to @{[NEWEST_PROTOCOL]}";
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Frame - Internal: messages to and from the sender process

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess>.

=cut
