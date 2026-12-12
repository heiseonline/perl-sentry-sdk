package Sentry::Internal::Client::Buffers;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type qw(CODE instance_of POSITIVE_NUMBER);
use Sentry::Internal::Client::Buffer::Batch    ();
use Sentry::Internal::Client::Buffer::Sessions ();
use Sentry::Internal::Client::Buffer::Spans    ();
use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::Transport::ClientReports qw(INTERNAL_SDK_ERROR);
use Sentry::Internal::Try                      qw(try_catch);

# The client's buffers by the type of the envelope items they send. Logs
# and metrics go in batches of at most 100: the most a log envelope may
# carry, the size the metrics spec suggests
# (https://develop.sentry.dev/sdk/telemetry/metrics/#buffering). Sessions
# are counted for a minute. Spans go by trace (see Sentry::Internal::Client::Buffer::Spans).

# A Sentry::Internal::Client::Sender
has sender => (isa => instance_of('Sentry::Internal::Client::Sender'));

# Seconds a batch of logs or metrics, or a trace's spans, waits for more
# (the option)
has batch_flush_interval => (required => 1, isa => POSITIVE_NUMBER);

# For the span buffer: the dynamic sampling context of a root span's trace
has sampling_context_of => (isa => CODE);

has _by_name => (
  is      => 'lazy',
  default => sub ($self) {
    return {
      sessions     => Sentry::Internal::Client::Buffer::Sessions->new,
      log          => $self->_batch(log          => 100),
      trace_metric => $self->_batch(trace_metric => 100),
      span         => Sentry::Internal::Client::Buffer::Spans->new(
        interval            => $self->batch_flush_interval,
        sampling_context_of => $self->sampling_context_of,
      ),
    };
  }
);

# The order in which they are sent at a flush
use constant _NAMES => qw(sessions log trace_metric span);

sub _batch ($self, $item_type, $max_items) {
  return Sentry::Internal::Client::Buffer::Batch->new(
    item_type => $item_type,
    max_items => $max_items,
    interval  => $self->batch_flush_interval,
  );
}

sub get ($self, $name) {
  return $self->_by_name->{$name} // die "No buffer $name\n";
}

# Sends the buffer if it is due or $send_now
sub add ($self, $name, $item, $send_now = !!0) {
  my $buffer = $self->get($name);
  $self->_send($buffer)
    if $buffer->add($item)
    || $send_now
    || $buffer->hands_over_at_once($self->sender, $item);
  return;
}

# The named buffers, else those that must not wait for the next request
sub send_buffered ($self, @names) {
  if (@names) {
    $self->_send($self->get($_), all => !!1) for @names;
    return;
  }
  $self->_send($self->get($_))
    for grep { $self->get($_)->sends_at_request_end } _NAMES;
  return;
}

# Returns whether anything was due
sub send_due ($self) {
  my @due = grep { $_->is_due } map { $self->get($_) } _NAMES;
  $self->_send($_) for @due;
  return !!@due;
}

sub send_all ($self) {
  $self->_send($self->get($_), all => !!1) for _NAMES;
  return;
}

sub _send ($self, $buffer, %args) {
  my $sender = $self->sender;
  for my $batch ($buffer->take_batches(%args)) {
    my @items = $batch->{items}->@*;
    try_catch(
      sub { $sender->send_items_in_trace($batch->{trace}, @items) },
      sub ($error) {
        my %types = map { ($_->type => 1) } @items;
        logger->error(
          "Sending buffered @{[ sort keys %types ]} failed: $error");
        $sender->record_lost_item(INTERNAL_SDK_ERROR, $_) for @items;
      }
    );
  }
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Buffers - Internal: the buffers of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
L<Sentry::Internal::Client::Buffer>s of a L<Sentry::Client> by name (C<sessions>,
C<log>, C<trace_metric>, C<span>; they wait C<batch_flush_interval>
seconds), and sending them with its C<sender> (a
L<Sentry::Internal::Client::Sender>): C<add>
sends a buffer once it is due, C<send_buffered>, C<send_due> and
C<send_all> back the client's methods of the same purpose. C<get> returns
a buffer by name and dies on unknown names.

=cut
