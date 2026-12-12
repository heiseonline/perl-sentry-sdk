package Sentry::Envelope;
use Sentry::Internal::Base -base;

use List::Util                 qw(any);
use Sentry::Internal::Clock    ();
use Sentry::Internal::JSON     qw(decode_json encode_json);
use Sentry::Envelope::Item     ();
use Sentry::Internal::ItemType ();

# https://develop.sentry.dev/sdk/foundations/envelopes/

has headers => (is => 'lazy', default => sub { {} });
has items   => (is => 'rw',   default => sub { [] });

# An envelope of items, e.g. sessions, or an event's (see
# Sentry::Internal::Event/to_envelope). $sdk: name and version.
sub for_items ($package, $dsn, $sdk, @items) {
  my $self = $package->new(headers => { _headers($dsn, $sdk) });
  $self->add_item($_) for @items;
  return $self;
}

sub _headers ($dsn, $sdk) {
  $sdk //= {};
  return (
    $dsn ? (dsn => $dsn->to_public_string) : (),
    $sdk->{name} && defined $sdk->{version}
    ? (sdk => { name => $sdk->{name}, version => "$sdk->{version}" })
    : (),
  );
}

sub add_item ($self, $item) {
  push $self->items->@*, $item;
  return $self;
}

# Errors and messages matter more than spans when time runs out
sub has_event ($self) {
  return !!any { $_->has_type(Sentry::Internal::ItemType::EVENT) }
    $self->items->@*;
}

# Removes the items $predicate returns true for and returns them
sub remove_items ($self, $predicate) {
  my (@kept, @removed);
  push @{ $predicate->($_) ? \@removed : \@kept }, $_ for $self->items->@*;
  $self->items(\@kept);
  return @removed;
}

# The envelope of bytes made by serialize, e.g. in the sender process.
# Payloads stay bytes, so that they are sent exactly as serialized; only
# client reports are decoded, the transport reads them. Dies on malformed
# input.
sub parse ($package, $bytes) {
  my ($header, $rest) = split /\n/, $bytes, 2;
  my $headers = decode_json($header);
  delete $headers->{sent_at};

  my $self = $package->new(headers => $headers);
  while (defined $rest && length $rest) {
    (my $item_header, $rest) = split /\n/, $rest, 2;
    my %headers = decode_json($item_header)->%*;
    my ($type, $length) = delete @headers{qw(type length)};
    die "envelope item without length\n" if !defined $length;
    die "envelope item truncated\n"      if length($rest // '') < $length;

    my $payload = substr $rest, 0, $length, '';
    $rest =~ s/\A\n//;
    $self->add_item(Sentry::Envelope::Item->new(
      type    => $type,
      headers => \%headers,
      payload => $type eq Sentry::Internal::ItemType::CLIENT_REPORT->value
      ? decode_json($payload)
      : $payload,
    ));
  }
  return $self;
}

# sent_at is the time of sending, so that Sentry can correct clock drift
sub serialize ($self) {
  my $headers = {
    $self->headers->%*,
    sent_at =>
      Sentry::Internal::Clock::rfc3339(Sentry::Internal::Clock::now())
  };
  return join "\n", encode_json($headers),
    map { $_->serialize } $self->items->@*;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Envelope - The unit of data a transport sends to Sentry

=head1 SYNOPSIS

  sub send_envelope ($self, $envelope) {
    my $body = $envelope->serialize;
    for my $item ($envelope->items->@*) {
      say $item->type;    # event, span, log ...
    }
    ...
  }

=head1 DESCRIPTION

An L<envelope|https://develop.sentry.dev/sdk/foundations/envelopes/>: headers
(event id, DSN, SDK, the dynamic sampling context of the trace) and items
(L<Sentry::Envelope::Item>). The client creates one per event, with the
event and its attachments, and one per batch of spans (of one trace), logs
or metrics, and passes it to the
L<Sentry::Transport>; L<Sentry::Transport::Http> adds client reports
itself. L<Sentry::Transport::Memory> keeps the envelopes for tests.

=head1 ATTRIBUTES

=head2 headers

The envelope headers, a hash reference.

=head2 items

The L<Sentry::Envelope::Item> objects, an array reference.

=head1 METHODS

=head2 parse

  my $envelope = Sentry::Envelope->parse($bytes);

The envelope of the bytes made by L</serialize>, e.g. in the sender
process (C<Sentry::Internal::Transport::SenderProcess>). Payloads stay bytes and
are sent as they are; only client reports are decoded. Dies on malformed
input.

=head2 serialize

  my $bytes = $envelope->serialize;

The envelope in the format of Sentry's envelope endpoint, with C<sent_at>
set to now: the headers as a JSON line, followed by each item:
its header line and its payload.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 for_items

  my $envelope = Sentry::Envelope->for_items($dsn, \%sdk, @items);

An envelope of items, e.g. sessions or check-ins, or those of an event
(see C<Sentry::Internal::Event>).

=head2 has_event

Whether the envelope carries an event (an error or message), which is sent
before others when not all may be sent in time.

=head2 add_item, remove_items

  $envelope->add_item($item);
  my @removed = $envelope->remove_items(sub ($item) { ... });

Add an item (returning the envelope), and remove the items the callback
returns true for (returning them), e.g. those of rate-limited categories.

=head1 SEE ALSO

L<Sentry::Transport>, L<Sentry::Envelope::Item>

=cut
