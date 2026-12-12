package Mock::Sentry::Transport::HTTP;
use Sentry::Internal::Base 'Sentry::Transport::Memory';

use POSIX ();
use Test::More;

# The timeouts, up to a tenth of a second: Sentry::Client passes what is
# left of its own
has flushes => (is => 'lazy', default => sub { [] });

# Called with the events sent so far on each flush
has on_flush => (is => 'rw');

# Errors and messages, in the order sent
sub events_sent ($self) {
  return $self->events;
}

# The trace headers of the envelopes
sub trace_headers ($self) {
  return [map { $_->headers->{trace} } $self->envelopes->@*];
}

sub flush ($self, $timeout = undef) {
  push $self->flushes->@*,
    defined $timeout ? POSIX::ceil($timeout * 10) / 10 : undef;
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
