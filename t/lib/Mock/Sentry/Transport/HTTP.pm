package Mock::Sentry::Transport::HTTP;
use Sentry::Base 'Sentry::Transport::Memory';

use Local::Sent qw(payloads_sent);
use Test::More;

has flushes => sub { [] };    # timeouts

# Called with the events sent so far on each flush
has on_flush => undef;

# Transactions as well, in the order sent
sub events_sent ($self) {
  return payloads_sent($self);
}

# The trace headers of the envelopes
sub trace_headers ($self) {
  return [map { $_->headers->{trace} } $self->envelopes->@*];
}

sub flush ($self, $timeout = undef) {
  push $self->flushes->@*, $timeout;
  $self->on_flush->($self->events_sent) if $self->on_flush;
  return 1;
}

sub expect_to_have_sent ($self) {
  ok $self->events_sent->@* > 0;
}

sub expect_not_to_have_sent ($self) {
  is $self->events_sent->@*, 0;
}

sub expect_to_have_sent_once ($self) {
  is $self->events_sent->@*, 1;
}

sub expect_to_have_sent_data ($self, %data) {
  my $event = $self->events_sent->[0];

  is $event->{$_} => $data{$_} for keys %data;
}

1;
