package Mock::Sentry::Delivery;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Delivery';

use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use Sentry::Internal::JSON qw(decode_json);
use Sentry::Internal::Transport::Response;
use Time::HiRes;

# Stands in for the blocking delivery of Sentry::Transport::Http, and with
# `loop` for its loop delivery, recording the requests of both. The loop
# delivery is usable while `in_loop` is set.

has requests      => (is => 'lazy', default => sub { [] });
has next_response => (is => 'rw',   default => sub { response() });
has in_loop       => (is => 'rw',   default => 0);

# Seconds each request takes
has delay => (is => 'rw', default => 0);

# A reference to the fake time of a test (of Sentry::Internal::Clock's
# system_monotonic, which deadlines go by): requests then advance it by
# `delay` instead of sleeping, so timing tests do not depend on the machine
has clock => (is => 'rw');

# Holds back the responses until respond() is called
has defer     => (is => 'rw', default => 0);
has _deferred => (is => 'rw', default => sub { [] });

sub response (%attributes) {
  return Sentry::Internal::Transport::Response->new(status => 200, %attributes);
}

# The loop delivery, sharing the requests and responses
has loop => (
  is      => 'lazy',
  default => sub ($self) { Mock::Sentry::Delivery::Loop->new(mock => $self) }
);

sub send ($self, $request) {
  return $self->record($request, !!0);
}

sub record ($self, $request, $background) {
  my $deadline     = $request->deadline;
  my $seconds_left = $deadline && $deadline->remaining;
  if ($self->delay) {
    $self->clock
      ? (${ $self->clock } += $self->delay)
      : Time::HiRes::sleep($self->delay);
  }
  my $envelope = parse_envelope($request->body);
  push $self->requests->@*, {
    url          => $request->url,
    headers      => $request->headers,
    raw          => $request->body,
    seconds_left => $seconds_left,                  # until its deadline, if any
    envelope     => $envelope,
    body         => $envelope->{items}[0]{payload},
    background   => $background,
  };

  my $response = $self->next_response;
  my $respond  = sub { $request->respond($response) };
  $self->defer ? push $self->_deferred->@*, $respond : $respond->();
  return !!1;
}

sub respond ($self) {
  my @callbacks = $self->_deferred->@*;
  $self->_deferred([]);
  $_->() for @callbacks;
  return;
}

sub flush ($self, $deadline) {
  return !$self->_deferred->@*;
}

# Takes gzip-compressed envelopes as well
sub parse_envelope ($body) {
  if ($body =~ /\A\x1f\x8b/) {
    gunzip(\(my $compressed = $body) => \my $decompressed)
      or die "gunzip failed: $GunzipError";
    $body = $decompressed;
  }

  my ($header, $rest) = split /\n/, $body, 2;
  my @items;
  while (defined $rest && length $rest) {
    (my $item_header, $rest) = split /\n/, $rest, 2;
    my $item    = decode_json($item_header);
    my $payload = substr $rest, 0, $item->{length};
    $rest = substr $rest, $item->{length};
    $rest =~ s/^\n//;
    push @items, { header => $item, payload => decode_json($payload) };
  }

  return { header => decode_json($header), items => \@items };
}

package Mock::Sentry::Delivery::Loop;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Delivery';

has 'mock';
has waited => (default => !!0);

sub is_usable ($self) { !!$self->mock->in_loop }

sub send ($self, $request) {
  return $self->mock->record($request, !!1);
}

sub flush ($self, $deadline) {
  return $self->mock->flush($deadline);
}

1;
