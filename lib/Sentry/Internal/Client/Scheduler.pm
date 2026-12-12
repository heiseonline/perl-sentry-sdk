package Sentry::Internal::Client::Scheduler;
use Sentry::Internal::Base -base;

use List::Util             qw(any min);
use Sentry::Internal::Type qw(CODE instance_of POSITIVE_NUMBER);
use Sentry::Internal::Client::Buffer::Batch    ();
use Sentry::Internal::Client::Buffer::Sessions ();
use Sentry::Internal::Client::Buffer::Spans    ();
use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::Transport::ClientReports qw(INTERNAL_SDK_ERROR);
use Sentry::Internal::Try                      qw(try_catch);

# When a client sends what it buffers: a batch once it is full, the
# buffers that must not wait when a request ends, those that are due while
# an event loop waits, all of them at flush. One per client: what used to
# be decided by flags of requests and by each loop's own timer.
#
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

# Loops sending what is due while they wait for requests (e.g.
# Mojolicious' daemon), by name: a code ref telling whether it does now.
# Process-wide, as the loops are: whichever client is in effect, they
# check its scheduler.
my %Loops;

# Without code, the loop of that name no longer does
sub register_loop ($class, $name, $sends_due = undef) {
  if (!defined $sends_due) {
    delete $Loops{$name};
    return;
  }
  die "The loop $name is no code reference\n" if ref $sends_due ne 'CODE';
  $Loops{$name} = $sends_due;
  return;
}

sub loop_sends_due ($class) {
  return any { $_->() } map { $Loops{$_} } sort keys %Loops;
}

# A request (or another unit of work) ended: what must not wait for the
# next one is sent with its events, after the response, instead of
# whenever the next log comes; a worker may wait long for its next
# request. Where a loop sends what is due while it waits, logs and
# metrics fill their batches (Spec: telemetry/logs/#buffering).
sub unit_of_work_ended ($self) {
  $self->send_buffered if !$self->loop_sends_due;
  return;
}

# Seconds until a loop checks again what is due, at most $max: batches
# must not wait longer than batch_flush_interval
sub check_interval ($self, $max) {
  return min($max, $self->batch_flush_interval);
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

Sentry::Internal::Client::Scheduler - Internal: when a client sends what it buffers

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
L<Sentry::Internal::Client::Buffer>s of a L<Sentry::Client> by name (C<sessions>,
C<log>, C<trace_metric>, C<span>; they wait C<batch_flush_interval>
seconds), and when they are sent with its C<sender> (a
L<Sentry::Internal::Client::Sender>): C<add> sends a buffer once it is
due, C<unit_of_work_ended> what must not wait for the next request unless
a loop sends what is due while it waits, C<send_due> what is due (loops
call it while they wait), C<send_all> everything (at flush).
C<send_buffered> sends the buffers named, else those that must not wait.
C<get> returns a buffer by name and dies on unknown names.

=head1 CLASS METHODS

=head2 register_loop

  Sentry::Internal::Client::Scheduler->register_loop('Mojo::IOLoop' => sub { ... });

Registers a loop that sends what is due while it waits for requests, with
code telling whether it does now: requests ending then leave logs and
metrics to their batches. A loop of the same name replaces the one
before; without code, the loop is removed.

=head2 loop_sends_due

Whether a loop does.

=head1 METHODS

=head2 check_interval

  my $seconds = $scheduler->check_interval($max);

When a loop checks again what is due: at most C<$max> seconds, sooner if
C<batch_flush_interval> is shorter.

=cut
