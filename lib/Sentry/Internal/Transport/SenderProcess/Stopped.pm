package Sentry::Internal::Transport::SenderProcess::Stopped;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type                            qw(ARRAY);
use Socket                                            qw(SHUT_WR);
use Sentry::Internal::Transport::SenderProcess::Frame qw(
  declined_because
  parse_ready
  read_frames
  READ_NOTHING_YET
  READ_SOME
  READY
);

# A sender stopped before it told whether it takes what it got: it may
# still decline it. The end of the socket tells it to end once it has
# read all, as any stopped sender; this process keeps reading until it
# hears READY or the sender ends, then lets go of the socket.

# Until it told
has _socket => (is => 'rw');

# The envelopes it got: its own if it gets ready
has got => (required => 1, isa => ARRAY);

has _in   => (default => '');
has _told => (is      => 'rw', default => !!0);
has _why  => (is      => 'rw');

# Once it told (see hear): undef if it takes what it got, else why it
# leaves it to this process
sub left_because ($self) { $self->_why }

sub after_stop ($class, $socket, @got) {
  shutdown $socket, SHUT_WR;
  return $class->new(_socket => $socket, got => \@got);
}

# Its socket, to wait for until it told
sub socket ($self) { $self->_socket }

# Reads what it told so far; returns whether it has told
sub hear ($self) {
  return !!1 if $self->_told;
  my $socket = $self->_socket;
  while (1) {
    my ($read, @frames) = read_frames($socket, \$self->{_in});
    if (my ($ready) = grep { $_->[0] eq READY } @frames) {
      return $self->_settle(declined_because(parse_ready($ready->[1])));
    }
    next       if $read eq READ_SOME;
    return !!0 if $read eq READ_NOTHING_YET;
    return $self->_settle('The sender process ended before it was ready');
  }
}

# Lets go of the socket: once it told, nothing it tells matters
sub _settle ($self, $why) {
  $self->_why($why)->_told(!!1)->_socket(undef);
  return !!1;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::SenderProcess::Stopped - Internal: a sender process stopped before it was ready

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::SenderProcess/"stop">.

=cut
