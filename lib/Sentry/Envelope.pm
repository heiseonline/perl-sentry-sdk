package Sentry::Envelope;
use Sentry::Base -base;

use List::Util             qw(any);
use POSIX                  qw(strftime);
use Sentry::JSON           qw(decode_json encode_json);
use Sentry::Envelope::Item ();
use Time::HiRes;

use constant _MILLISECONDS_PER_SECOND => 1000;

# https://develop.sentry.dev/sdk/data-model/envelopes/

has headers => sub { {} };
has items   => sub { [] };

sub for_event ($package, $event, $dsn, $sampling_context = undef) {
  my $sdk = $event->{sdk} // {};

  my %headers = (event_id => $event->{event_id});
  $headers{dsn} = $dsn->to_public_string if $dsn;
  $headers{sdk} = { name => $sdk->{name}, version => "$sdk->{version}" }
    if $sdk->{name} && defined $sdk->{version};
  if (my $trace = _dynamic_sampling_context($event, $dsn, $sampling_context)) {
    $headers{trace} = $trace;
  }

  return $package->new(headers => \%headers)
    ->add_item(Sentry::Envelope::Item->for_event($event));
}

# https://develop.sentry.dev/sdk/telemetry/traces/dynamic-sampling-context/
# The one of the trace, which is frozen; what the event tells if a hook
# removed it
sub _dynamic_sampling_context ($event, $dsn, $sampling_context) {
  return $sampling_context if $sampling_context;

  my $contexts = $event->{contexts};
  my $trace    = ref $contexts eq 'HASH' && $contexts->{trace};
  my $trace_id = ref $trace eq 'HASH'    && $trace->{trace_id} or return undef;

  my %context = (
    trace_id    => $trace_id,
    public_key  => $dsn && $dsn->user,
    release     => $event->{release},
    environment => $event->{environment},
  );

  return { map { defined $context{$_} ? ($_ => $context{$_}) : () }
      keys %context };
}

sub add_item ($self, $item) {
  push $self->items->@*, $item;
  return $self;
}

# Errors and messages matter more than transactions when time runs out
sub has_event ($self) {
  return (any { $_->type eq 'event' } $self->items->@*) ? 1 : 0;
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
      payload => $type eq 'client_report' ? decode_json($payload) : $payload,
    ));
  }
  return $self;
}

# sent_at is the time of sending, so that Sentry can correct clock drift
sub serialize ($self) {
  my $headers = { $self->headers->%*, sent_at => _rfc3339(Time::HiRes::time) };
  return join "\n", encode_json($headers),
    map { $_->serialize } $self->items->@*;
}

sub _rfc3339 ($epoch) {
  my $milliseconds = int(($epoch - int $epoch) * _MILLISECONDS_PER_SECOND);
  return strftime('%Y-%m-%dT%H:%M:%S', gmtime $epoch)
    . sprintf('.%03dZ', $milliseconds);
}

1;

=encoding utf8

=head1 NAME

Sentry::Envelope - The unit of data a transport sends to Sentry

=head1 SYNOPSIS

  sub send_envelope ($self, $envelope) {
    my $body = $envelope->serialize;
    for my $item ($envelope->items->@*) {
      say $item->type;    # event or transaction
    }
    ...
  }

=head1 DESCRIPTION

An L<envelope|https://develop.sentry.dev/sdk/data-model/envelopes/>: headers
(event id, DSN, SDK, the dynamic sampling context of the trace) and items
(L<Sentry::Envelope::Item>). The client creates one per event, with the
event or transaction as its only item, and passes it to the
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
process (L<Sentry::Transport::SenderProcess>). Payloads stay bytes and
are sent as they are; only client reports are decoded. Dies on malformed
input.

=head2 serialize

  my $bytes = $envelope->serialize;

The envelope in the format of Sentry's envelope endpoint, with C<sent_at>
set to now: the headers as a JSON line, followed by each item:
its header line and its payload.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 for_event

  my $envelope = Sentry::Envelope->for_event(\%event, $dsn, \%sampling_context);

The envelope of an event or transaction.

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
