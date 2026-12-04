package Sentry::Envelope::Item;
use Sentry::Base -base;

use Hash::Util   qw(lock_hashref_recurse);
use Sentry::JSON qw(decode_json encode_json);
use Sentry::Try  qw(try_catch);

# https://develop.sentry.dev/sdk/expected-features/rate-limiting/#definitions
use constant INTERNAL_CATEGORY => 'internal';

use constant _CATEGORY_OF_TYPE => lock_hashref_recurse({
  attachment       => 'attachment',
  check_in         => 'monitor',
  client_report    => INTERNAL_CATEGORY,
  event            => 'error',
  feedback         => 'feedback',
  log              => 'log_item',
  profile          => 'profile',
  profile_chunk    => 'profile_chunk',
  replay_event     => 'replay',
  replay_recording => 'replay',
  security         => 'security',
  session          => 'session',
  sessions         => 'session',
  span             => 'span',
  statsd           => 'metric_bucket',
  trace_metric     => 'trace_metric',
  transaction      => 'transaction',
});

# Items carrying a batch of logs or metrics: their content type, and the
# category counting their size in client reports
use constant _BATCHES => lock_hashref_recurse({
  log => {
    content_type  => 'application/vnd.sentry.items.log+json',
    byte_category => 'log_byte',
  },
  trace_metric => {
    content_type  => 'application/vnd.sentry.items.trace-metric+json',
    byte_category => 'trace_metric_byte',
  },
});

has type => sub { die 'type is required' };

# A data structure (serialized as JSON) or a byte string, e.g. an attachment
has payload => sub { {} };

# Additional item headers, e.g. filename and content_type of an attachment
has headers => sub { {} };

# The item of an error, message, transaction or feedback event
sub for_event ($class, $event) {
  my $type = $event->{type} // '';
  return $class->new(
    type    => $type eq 'transaction' || $type eq 'feedback' ? $type : 'event',
    payload => $event,
  );
}

# The item of a batch of logs or metrics, see
# https://develop.sentry.dev/sdk/telemetry/logs/#log-envelope-item
sub for_batch ($class, $type, $items) {
  die "No batch item type $type\n" if !exists _BATCHES->{$type};
  my $batch = _BATCHES->{$type};
  return $class->new(
    type    => $type,
    headers => {
      content_type => $batch->{content_type},
      item_count   => scalar $items->@*
    },
    payload => { version => 2, items => $items },
  );
}

sub category ($self) {
  my $type = $self->type;
  return
    exists _CATEGORY_OF_TYPE->{$type} ? _CATEGORY_OF_TYPE->{$type} : 'default';
}

# What a discarded item counts as in client reports: Sentry extracts a span
# of each transaction in addition to its child spans, batches count their
# logs or metrics and their size, attachments their size
sub quantities ($self) {
  my $type     = $self->type;
  my $category = $self->category;
  if ($type eq 'transaction') {
    my $spans = _data($self->payload)->{spans};
    return ($category => 1, span => 1 + (ref $spans eq 'ARRAY' ? @$spans : 0));
  }
  if (exists _BATCHES->{$type}) {
    my $batch = _BATCHES->{$type};
    return (
      $category               => $self->headers->{item_count} // 0,
      $batch->{byte_category} => length $self->_bytes,
    );
  }

  # Empty attachments count, too
  return ($category => length($self->_bytes) || 1) if $type eq 'attachment';
  return ($category => 1);
}

# A parsed envelope (Sentry::Envelope->parse) keeps the bytes
sub _data ($payload) {
  return $payload if ref $payload eq 'HASH';
  return {}       if ref $payload;
  my $data = try_catch(sub { decode_json($payload) }, sub ($) {undef});
  return ref $data eq 'HASH' ? $data : {};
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
L<envelope items|https://develop.sentry.dev/sdk/data-model/envelopes/#items>.

=head1 ATTRIBUTES

=head2 type

The item type, e.g. C<event>, C<transaction> or C<client_report>.

=head2 payload

The content: a data structure, serialized as JSON, or a byte string.

=head2 headers

Further item headers, a hash reference (C<type> and C<length> are added on
serialization).

=head1 METHODS

=head2 category

The L<data category|https://develop.sentry.dev/sdk/expected-features/rate-limiting/#definitions>
of the item type, e.g. C<error> for C<event>, which rate limits and client
reports count by; C<default> for unknown types.

=head2 serialize

  my $bytes = $item->serialize;

The item headers as JSON line, followed by the payload.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 for_event

The item of an error, message, transaction or feedback event.

=head2 for_batch

  my $item = Sentry::Envelope::Item->for_batch(log => \@logs);

The item of a batch of logs (C<log>) or metrics (C<trace_metric>).

=head2 quantities

What a discarded item counts as in client reports: a transaction also
counts its spans, a batch its logs or metrics and their size in bytes, an
attachment its size in bytes.

=head2 INTERNAL_CATEGORY

A constant: the category of SDK-internal items (client reports), which is never rate
limited nor reported as discarded.

=head1 SEE ALSO

L<Sentry::Envelope>

=cut
