package Sentry::Envelope::Item;
use Sentry::Internal::Base -base;

use Scalar::Util                   qw(blessed);
use Sentry::Internal::DataCategory ();
use Sentry::Internal::ItemType     ();
use Sentry::Internal::JSON         qw(encode_json);

# A string, as applications see it: a Sentry::Internal::ItemType given
# becomes its value
has type => (required => 1);

# A data structure (serialized as JSON) or a byte string, e.g. an attachment
has payload => (is => 'rw', default => sub { {} });

# Additional item headers, e.g. filename and content_type of an attachment
has headers => (is => 'lazy', default => sub { {} });

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->{type} = $self->{type}->value if blessed $self->{type};
  return $self;
}

# The item of at most 1000 spans of one trace, see
# https://develop.sentry.dev/sdk/telemetry/spans/#span-v2-envelope-item-header.
# Without ingest_settings: a server knows the user's address and user agent,
# Relay would take those of the server.
use constant MAX_SPANS => 1000;

sub for_spans ($class, $spans) {
  die "Too many spans for one item\n" if $spans->@* > MAX_SPANS;
  return $class->new(
    type    => Sentry::Internal::ItemType::SPAN,
    headers => {
      content_type => 'application/vnd.sentry.items.span.v2+json',
      item_count   => scalar $spans->@*,
    },
    payload => { version => 2, items => $spans },
  );
}

# The item of a batch of logs or metrics, see
# https://develop.sentry.dev/sdk/telemetry/logs/#log-envelope-item
sub for_batch ($class, $type, $items) {
  my $batch_type = Sentry::Internal::ItemType->parse($type);
  die "No batch item type $type\n" if !$batch_type || !$batch_type->is_batch;
  return $class->new(
    type    => $batch_type,
    headers => {
      content_type => $batch_type->batch_content_type,
      item_count   => scalar $items->@*
    },
    payload => { version => 2, items => $items },
  );
}

# undef for types the SDK does not know
sub item_type ($self) {
  return Sentry::Internal::ItemType->parse($self->type);
}

sub has_type ($self, $type) {
  return $self->type eq $type->value;
}

sub data_category ($self) {
  my $type = $self->item_type;
  return $type ? $type->category : Sentry::Internal::DataCategory::DEFAULT;
}

sub category ($self) {
  return $self->data_category->value;
}

# What a discarded item counts as in client reports: spans and batches
# count what they hold, batches their size as well, attachments their size
sub quantities ($self) {
  my $type     = $self->item_type;
  my $category = $self->data_category;
  return [$category, $self->headers->{item_count} // 0]
    if $self->has_type(Sentry::Internal::ItemType::SPAN);
  if ($type && $type->is_batch) {
    return (
      [$category,            $self->headers->{item_count} // 0],
      [$type->byte_category, length $self->_bytes],
    );
  }

  # Empty attachments count, too
  return [$category, length($self->_bytes) || 1]
    if $self->has_type(Sentry::Internal::ItemType::ATTACHMENT);
  return [$category, 1];
}

sub _bytes ($self) {
  my $payload = $self->payload;
  return ref $payload ? encode_json($payload) : $payload;
}

sub serialize ($self) {
  my $bytes  = $self->_bytes;
  my $header = encode_json(
    { $self->headers->%*, type => $self->type, length => length $bytes });

  return "$header\n$bytes";
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Envelope::Item - One item of an envelope, e.g. an event

=head1 SYNOPSIS

  for my $item ($envelope->items->@*) {
    next if $item->type ne 'event';
    say $item->payload->{event_id};
  }

=head1 DESCRIPTION

An item of a L<Sentry::Envelope>, see
L<envelope items|https://develop.sentry.dev/sdk/foundations/envelopes/#items>.

=head1 CONSTRUCTOR

=head2 new

  my $item = Sentry::Envelope::Item->new(type => 'event', payload => \%event);

Takes the attributes below.

=head1 ATTRIBUTES

=head2 type

The item type, e.g. C<event>, C<span> or C<client_report>.

=head2 payload

The content: a data structure, serialized as JSON, or a byte string.

=head2 headers

Further item headers, a hash reference (C<type> and C<length> are added on
serialization).

=head1 METHODS

=head2 category

The L<data category|https://develop.sentry.dev/sdk/foundations/transport/rate-limiting/#definitions>
of the item type, e.g. C<error> for C<event>, which rate limits and client
reports count by; C<default> for unknown types.

=head2 serialize

  my $bytes = $item->serialize;

The item headers as JSON line, followed by the payload.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 for_spans

  my $item = Sentry::Envelope::Item->for_spans(\@spans);

The item of at most L</MAX_SPANS> spans (span v2) of one trace.

=head2 for_batch

  my $item = Sentry::Envelope::Item->for_batch(log => \@logs);

The item of a batch of logs (C<log>) or metrics (C<trace_metric>).

=head2 item_type, has_type, data_category

The type as C<Sentry::Internal::ItemType> (undef for types the SDK does
not know), whether it is the one given, and the category as
C<Sentry::Internal::DataCategory>.

=head2 quantities

  my @quantities = $item->quantities;    # ([$data_category, $quantity], ...)

What a discarded item counts as in client reports, per
C<Sentry::Internal::DataCategory>: the spans of a span item, the logs or
metrics of a batch and their size in bytes, the size in bytes of an
attachment.

=head2 MAX_SPANS

1000, the most spans an item may hold.

=head1 SEE ALSO

L<Sentry::Envelope>

=cut
