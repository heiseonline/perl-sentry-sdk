package Sentry::Envelope::Item;
use Mojo::Base -base, -signatures;

use Hash::Util qw(lock_hashref_recurse);
use Mojo::JSON qw(encode_json);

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
  transaction      => 'transaction',
});

has type => sub { die 'type is required' };

# A data structure (serialized as JSON) or a byte string, e.g. an attachment
has payload => sub { {} };

# Additional item headers, e.g. filename and content_type of an attachment
has headers => sub { {} };

# The item of an error, message or transaction event
sub for_event ($class, $event) {
  return $class->new(
    type => ($event->{type} // '') eq 'transaction' ? 'transaction' : 'event',
    payload => $event,
  );
}

sub category ($self) {
  my $type = $self->type;
  return
    exists _CATEGORY_OF_TYPE->{$type} ? _CATEGORY_OF_TYPE->{$type} : 'default';
}

# What a discarded item counts as in client reports: Sentry extracts a span
# of each transaction in addition to its child spans
sub quantities ($self) {
  my $category = $self->category;
  return ($category => 1) if $self->type ne 'transaction';

  my $spans = ref $self->payload eq 'HASH' && $self->payload->{spans};
  return ($category => 1, span => 1 + (ref $spans eq 'ARRAY' ? @$spans : 0));
}

sub serialize ($self) {
  my $payload = $self->payload;
  my $bytes   = ref $payload ? encode_json($payload) : $payload;
  my $header  = encode_json(
    { $self->headers->%*, type => $self->type, length => length $bytes });

  return "$header\n$bytes";
}

1;
