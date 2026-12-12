package Sentry::Internal::Transport::ClientReports;
use Sentry::Internal::Base -base;

# https://develop.sentry.dev/sdk/telemetry/client-reports/

use Exporter                       qw(import);
use Sentry::Internal::Clock        ();
use Sentry::Internal::DataCategory ();
use Sentry::Envelope::Item         ();
use Sentry::Internal::ItemType     ();
use Sentry::Internal::JSON         qw(encode_json);

# The discard reasons of the protocol the SDK uses
use constant {
  BACKPRESSURE       => 'backpressure',
  BEFORE_SEND        => 'before_send',
  BUFFER_OVERFLOW    => 'buffer_overflow',
  CALLBACK_ERROR     => 'callback_error',
  EVENT_PROCESSOR    => 'event_processor',
  IGNORED            => 'ignored',
  INTERNAL_SDK_ERROR => 'internal_sdk_error',
  INVALID            => 'invalid',
  NETWORK_ERROR      => 'network_error',
  NO_PARENT_SPAN     => 'no_parent_span',
  QUEUE_OVERFLOW     => 'queue_overflow',
  RATELIMIT_BACKOFF  => 'ratelimit_backoff',
  SAMPLE_RATE        => 'sample_rate',
  SEND_ERROR         => 'send_error',
};

our @EXPORT_OK = qw(BACKPRESSURE BEFORE_SEND BUFFER_OVERFLOW CALLBACK_ERROR
  EVENT_PROCESSOR IGNORED INTERNAL_SDK_ERROR INVALID NETWORK_ERROR NO_PARENT_SPAN QUEUE_OVERFLOW
  RATELIMIT_BACKOFF SAMPLE_RATE SEND_ERROR);

# client-reports.mdx, envelope item
use constant _MAX_ITEM_SIZE => 4 * 1024;

# reason => category => quantity
has _quantities => (is => 'lazy', default => sub { {} });

# $category: a Sentry::Internal::DataCategory
sub record ($self, $reason, $category, $quantity = 1) {
  $self->_quantities->{$reason}{ $category->value } += $quantity
    if $quantity > 0;
  return $self;
}

# Reports about reports would never end
sub record_item ($self, $reason, $item) {
  return $self if $item->data_category->is_internal;
  $self->record($reason, @$_) for $item->quantities;
  return $self;
}

sub record_envelope ($self, $reason, $envelope) {
  $self->record_item($reason, $_) for $envelope->items->@*;
  return $self;
}

sub is_empty ($self) {
  return !keys $self->_quantities->%*;
}

# The recorded discards, sorted by reason and category
sub discarded_events ($self) {
  my $quantities = $self->_quantities;
  my @discarded;
  for my $reason (sort keys $quantities->%*) {
    push @discarded, map {
      +{
        reason   => $reason,
        category => $_,
        quantity => $quantities->{$reason}{$_}
      }
    } sort keys $quantities->{$reason}->%*;
  }
  return \@discarded;
}

# The report item of the recorded discards, which are forgotten; undef if
# there are none. Those beyond the size limit of a report item stay for
# the next one.
sub take_item ($self) {
  return undef if $self->is_empty;

  my $timestamp = int Sentry::Internal::Clock::now();
  my $size
    = length encode_json({ timestamp => $timestamp, discarded_events => [] });
  my @discarded;
  for my $discard ($self->discarded_events->@*) {
    $size += length(encode_json($discard)) + 1;    # and a comma
    last if $size > _MAX_ITEM_SIZE && @discarded;
    push @discarded, $discard;
  }
  $self->_forget($_) for @discarded;
  return Sentry::Envelope::Item->new(
    type    => Sentry::Internal::ItemType::CLIENT_REPORT,
    payload => { timestamp => $timestamp, discarded_events => \@discarded },
  );
}

sub _forget ($self, $discard) {
  my ($reason, $category) = $discard->@{qw(reason category)};
  my $quantities = $self->_quantities;
  delete $quantities->{$reason}{$category};
  delete $quantities->{$reason} if !keys $quantities->{$reason}->%*;
  return;
}

# Puts the discards of a report item that could not be sent back
sub restore_item ($self, $item) {
  for my $discard ($item->payload->{discarded_events}->@*) {
    $self->record($discard->{reason},
      Sentry::Internal::DataCategory->parse($discard->{category}),
      $discard->{quantity});
  }
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::ClientReports - Internal: counts what the SDK dropped

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Counts
discarded events and spans by reason and data category and
turns them into the client report items of L<Sentry::Transport::Http>. See
L<Sentry::SDK/"send_client_reports"> and
L<Sentry::Transport/"record_lost_event">.

=cut
