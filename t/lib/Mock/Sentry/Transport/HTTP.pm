package Mock::Sentry::Transport::HTTP;
use Mojo::Base -base, -signatures;

use Test::More;

has events_sent       => sub { [] };
has sampling_contexts => sub { [] };    # of each event
has flushes           => sub { [] };    # timeouts

# Called with the events sent so far on each flush
has on_flush => undef;

sub send ($self, $event, $sampling_context = undef) {
  push $self->events_sent->@*,       $event;
  push $self->sampling_contexts->@*, $sampling_context;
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
