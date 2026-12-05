package Sentry::Client::Buffers;
use Sentry::Base -base;

use Scalar::Util                     qw(weaken);
use Sentry::Client::Buffer::Batch    ();
use Sentry::Client::Buffer::Sessions ();
use Sentry::Logger                   qw(logger);
use Sentry::Transport::ClientReports qw(INTERNAL_SDK_ERROR);
use Sentry::Try                      qw(try_catch);

# The client's buffers by the type of the envelope items they send, like
# the log and metrics batchers and the session flusher sentry-python's
# client holds. Logs go in batches of at most 100 (the most an envelope may
# carry), metrics of 1000, as in sentry-python; sessions are counted for a
# minute.

has client => undef;    # weak: the client holds us

has _by_name => sub {
  return {
    sessions     => Sentry::Client::Buffer::Sessions->new,
    log          => _batch(log          => 100),
    trace_metric => _batch(trace_metric => 1000),
  };
};

# The order in which they are sent at a flush
use constant _NAMES => qw(sessions log trace_metric);

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  weaken $self->{client};
  return $self;
}

sub _batch ($item_type, $max_items) {
  return Sentry::Client::Buffer::Batch->new(
    item_type => $item_type,
    max_items => $max_items
  );
}

sub get ($self, $name) {
  return $self->_by_name->{$name} // die "No buffer $name\n";
}

# Sends the buffer if it is due or $send_now
sub add ($self, $name, $item, $send_now = !!0) {
  my $buffer = $self->get($name);
  $self->_send($buffer) if $buffer->add($item) || $send_now;
  return;
}

# The named buffers, else those that must not wait for the next request
sub send_buffered ($self, @names) {
  @names = grep { $self->get($_)->sends_at_request_end } _NAMES if !@names;
  $self->_send($self->get($_)) for @names;
  return;
}

# Returns whether anything was due
sub send_due ($self, $now) {
  my @due = grep { $_->is_due($now) } map { $self->get($_) } _NAMES;
  $self->_send($_) for @due;
  return !!@due;
}

sub send_all ($self) {
  $self->_send($self->get($_)) for _NAMES;
  return;
}

sub _send ($self, $buffer) {
  my $client = $self->client       or return;
  my @items  = $buffer->take_items or return;
  try_catch(
    sub { $client->send_items(@items) },
    sub ($error) {
      my %types = map { ($_->type => 1) } @items;
      logger->error(
        "Sending buffered @{[ sort keys %types ]} failed: $error");
      $client->record_lost_item(INTERNAL_SDK_ERROR, $_) for @items;
    }
  );
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::Buffers - Internal: the buffers of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
L<Sentry::Client::Buffer>s of a L<Sentry::Client> by name (C<sessions>,
C<log>, C<trace_metric>), and sending them through the client: C<add>
sends a buffer once it is due, C<send_buffered>, C<send_due> and
C<send_all> back the client's methods of the same purpose. C<get> returns
a buffer by name and dies on unknown names.

=cut
