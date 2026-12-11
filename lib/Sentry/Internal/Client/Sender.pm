package Sentry::Internal::Client::Sender;
use Sentry::Internal::Base -base;

use Scalar::Util             qw(blessed);
use Sentry::Envelope         ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try    qw(try_catch);

# The client's way to its transport: envelopes of items, and the client
# reports of what was lost. Shared with the client's parts, which need no
# more of the client.

use constant _MAX_ITEMS_PER_ENVELOPE => 100;

has transport => undef;
has dsn       => undef;    # a Sentry::DSN, undef without one
has sdk       => undef;    # the sdk metadata of the envelope headers

# An error, message or feedback (a Sentry::Internal::Event), with the items that
# come with it (attachments) and the dynamic sampling context of its trace
sub send_event ($self, $event, $sampling_context, @items) {
  $self->transport->send_envelope(
    $event->to_envelope($self->dsn, $sampling_context, @items));
  return;
}

sub send_items ($self, @items) {
  while (my @batch = splice @items, 0, _MAX_ITEMS_PER_ENVELOPE) {
    $self->transport->send_envelope(
      Sentry::Envelope->for_items($self->dsn, $self->sdk, @batch));
  }
  return;
}

# Items of one trace, with its dynamic sampling context as envelope header
# (spans require it); without one as send_items
sub send_items_in_trace ($self, $trace, @items) {
  return $self->send_items(@items) if !$trace;
  while (my @batch = splice @items, 0, _MAX_ITEMS_PER_ENVELOPE) {
    my $envelope = Sentry::Envelope->for_items($self->dsn, $self->sdk, @batch);
    $envelope->headers->{trace} = $trace;
    $self->transport->send_envelope($envelope);
  }
  return;
}

# Whether the transport counts request sessions itself and sends them
# every minute (see Sentry::Transport::Http). Transports need not know.
sub aggregates_sessions ($self) {
  my $transport = $self->transport;
  return !!($transport->can('aggregates_sessions')
    && $transport->aggregates_sessions);
}

# Never fails: recording a loss must not lose more
sub record_lost_item ($self, $reason, $item) {
  try_catch(
    sub { $self->transport->record_lost_item($reason, $item) },
    sub ($error) { logger->error("Recording a discard failed: $error") }
  );
  return;
}

# $category: a Sentry::Internal::DataCategory, or a string of the
# application's. Transports, which applications may write, get the string.
sub record_lost_event ($self, $reason, $category, $quantity = 1) {
  $category = $category->value if blessed $category;
  try_catch(
    sub { $self->transport->record_lost_event($reason, $category, $quantity) },
    sub ($error) { logger->error("Recording a discard failed: $error") }
  );
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Sender - Internal: sends items through a client's transport

=head1 SYNOPSIS

  my $sender = Sentry::Internal::Client::Sender->new(
    transport => $transport, dsn => $dsn, sdk => \%sdk_metadata);
  $sender->send_items(@items);
  $sender->record_lost_item(before_send => $item);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<send_items> sends L<Sentry::Envelope::Item>s in envelopes of at most 100
items, C<send_items_in_trace($dynamic_sampling_context, @items)> with the
C<trace> envelope header. C<send_event($event, $dynamic_sampling_context,
@items)> sends an event with the items that come with it (attachments).
C<record_lost_item> and C<record_lost_event> pass a loss on to the
transport's client reports and log instead of dying if that fails.

=cut
