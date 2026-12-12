package Sentry::Transport::Memory;
use Sentry::Internal::Base 'Sentry::Transport';

use Carp                                       qw(croak);
use Sentry::Internal::ItemType                 ();
use Sentry::Internal::Transport::ClientReports ();

# Also for subclasses the application makes of it, as for integrations
Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'die');

has envelopes => (is => 'rw', default => sub { [] });

sub send_envelope ($self, $envelope) {
  push $self->envelopes->@*, $envelope;
  return;
}

# Errors and messages
sub events ($self) {
  return $self->_payloads(Sentry::Internal::ItemType::EVENT);
}

sub feedback ($self) {
  return $self->_payloads(Sentry::Internal::ItemType::FEEDBACK);
}

sub check_ins ($self) {
  return $self->_payloads(Sentry::Internal::ItemType::CHECK_IN);
}

# Sessions of programs, one item each, and the counts of request sessions
sub sessions ($self) {
  return $self->_payloads(Sentry::Internal::ItemType::SESSION);
}

sub session_aggregates ($self) {
  return $self->_payloads(Sentry::Internal::ItemType::SESSIONS);
}

# The single logs and metric values of all batches
sub logs ($self) {
  return [map { $_->{items}->@* }
      $self->_payloads(Sentry::Internal::ItemType::LOG)->@*];
}

sub metrics ($self) {
  return [map { $_->{items}->@* }
      $self->_payloads(Sentry::Internal::ItemType::TRACE_METRIC)->@*];
}

# The single spans of all span items, as sent, and those of them that are
# root spans
sub spans ($self) {
  return [map { $_->{items}->@* }
      $self->_payloads(Sentry::Internal::ItemType::SPAN)->@*];
}

sub root_spans ($self) {
  return [grep { $_->{is_segment} } $self->spans->@*];
}

# Those sent in the envelope of the event, e.g. of an error or feedback
sub attachments ($self, $event) {
  my $event_id = $event->{event_id} // return [];
  return [map { +{ $_->headers->%*, bytes => $_->payload } }
    grep { $_->has_type(Sentry::Internal::ItemType::ATTACHMENT) }
    map  { $_->items->@* }
    grep { ($_->headers->{event_id} // '') eq $event_id }
      $self->envelopes->@*];
}

# The exception values of an event, as Sentry orders them: the one thrown
# last, its causes before it. A copy, without autovivifying the event.
sub exceptions ($self, $event) {
  return []                                  if !defined $event;
  croak 'exceptions needs an event (a hash)' if ref $event ne 'HASH';
  my $exception = $event->{exception};
  my $values    = ref $exception eq 'HASH' ? $exception->{values} : undef;
  return ref $values eq 'ARRAY' ? [$values->@*] : [];
}

sub discarded_events ($self) {
  return $self->client_reports->discarded_events;
}

sub clear ($self) {
  $self->envelopes([]);
  $self->client_reports(Sentry::Internal::Transport::ClientReports->new);
  return $self;
}

# In the order they were sent
sub _payloads ($self, $type) {
  return [map { $_->payload }
    grep { $_->has_type($type) } map { $_->items->@* } $self->envelopes->@*];
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Memory - Keeps envelopes instead of sending them

=head1 SYNOPSIS

  use Sentry::SDK;
  use Sentry::Transport::Memory;

  my $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $transport });

  Sentry::SDK->capture_message('hello');
  is $transport->events->[0]{message}, 'hello';

=head1 DESCRIPTION

A L<Sentry::Transport> for tests: it sends nothing and keeps the
envelopes. No DSN is needed when a transport is passed.

=head1 TESTING AN APPLICATION

Use L<Sentry::Test>: it captures into this transport whenever and however
the application initializes the SDK. Events are kept as they would be
sent, after L<Sentry::SDK/"before_send"> and the event processors.
What was dropped instead
(sampling, C<before_send>, C<ignore_errors>...) shows up in
L</discarded_events>.

=head1 ATTRIBUTES

=head2 envelopes

The L<Sentry::Envelope> objects sent, oldest first.

=head1 METHODS

=head2 new

  my $transport = Sentry::Transport::Memory->new;

Dies on unknown arguments.

=head2 send_envelope

Keeps the envelope.

=head2 events

  my $events = $transport->events;

The payloads of the event items of all envelopes: errors and messages.

=head2 feedback

  my $feedback = $transport->feedback;

The payloads of the feedback items of all envelopes (see
L<Sentry::SDK/"capture_feedback">).

=head2 check_ins

  my $check_ins = $transport->check_ins;

The payloads of the check-in items of all envelopes (see
L<Sentry::SDK/"CRON MONITORING">).

=head2 sessions

  my $sessions = $transport->sessions;

The payloads of the session items of all envelopes: the sessions of
programs (see L<Sentry::SDK/"RELEASE HEALTH">), each sent once it ended.

=head2 session_aggregates

  my $aggregates = $transport->session_aggregates;

The payloads of the sessions items of all envelopes: the request sessions
of servers, counted per release, environment and minute.

=head2 logs

  my $logs = $transport->logs;

The logs of all log batches (see L<Sentry::SDK/"LOGS">), with their typed
attributes as sent, e.g.
C<< { type => 'string', value => 'checkout' } >>. Logs still buffered by
the client are not here yet.

=head2 metrics

  my $metrics = $transport->metrics;

The metric values of all batches (see L<Sentry::SDK/"METRICS">), like
L</logs>.

=head2 spans, root_spans

  my $spans = $transport->spans;
  my ($request) = grep { $_->{name} eq 'GET /' } $transport->root_spans->@*;

The spans of all span items (see L<Sentry::SDK/"TRACING">), oldest first,
with their typed attributes as sent; and those of them that are root spans
(C<is_segment> true): the spans of requests and jobs. Spans still buffered
by the client are not here yet.

=head2 attachments

  my $attachments = $transport->attachments($event);
  # [{ filename => 'payload.json', content_type => 'application/json',
  #    bytes => '{...}' }]

The attachments sent with an event of L</events> or L</feedback>: the
headers of each attachment item and its C<bytes>.

=head2 exceptions

  my $exceptions = $transport->exceptions($event);

The exception values of an event of L</events>, as Sentry orders them:
the exception thrown last, its causes before it. An empty list for an
event without exception and for C<undef>; dies for anything but a hash.

=head2 discarded_events

  my $discarded = $transport->discarded_events;
  # [{ reason => 'before_send', category => 'error', quantity => 1 }]

What the SDK discarded instead of sending, as client reports would send it,
sorted by reason and category.

=head2 clear

  $transport->clear;

Forgets the envelopes and the discards.

=cut
