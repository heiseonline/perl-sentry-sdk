package Sentry::Envelope::Item;
use Mojo::Base -base, -signatures;

use Hash::Util qw(lock_hashref_recurse);
use Mojo::JSON qw(encode_json);

# https://develop.sentry.dev/sdk/expected-features/rate-limiting/#definitions
use constant _CATEGORY_OF_TYPE => lock_hashref_recurse({
  attachment       => 'attachment',
  check_in         => 'monitor',
  client_report    => 'internal',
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

sub category ($self) {
  my $type = $self->type;
  return
    exists _CATEGORY_OF_TYPE->{$type} ? _CATEGORY_OF_TYPE->{$type} : 'default';
}

sub serialize ($self) {
  my $payload = $self->payload;
  my $bytes   = ref $payload ? encode_json($payload) : $payload;
  my $header  = encode_json(
    { $self->headers->%*, type => $self->type, length => length $bytes });

  return "$header\n$bytes";
}

1;
