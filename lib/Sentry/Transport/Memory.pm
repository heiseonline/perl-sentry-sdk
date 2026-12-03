package Sentry::Transport::Memory;
use Sentry::Base 'Sentry::Transport';

use Sentry::Transport::ClientReports ();
use Sentry::Util                     qw(reject_unknown_attributes);

has envelopes => sub { [] };

sub new ($class, @args) {
  return reject_unknown_attributes($class->SUPER::new(@args));
}

sub send_envelope ($self, $envelope) {
  push $self->envelopes->@*, $envelope;
  return;
}

# The events and transactions of all envelopes, in the order they were sent
sub events ($self) {
  return [map { $_->payload }
    grep { $_->type eq 'event' || $_->type eq 'transaction' }
    map { $_->items->@* } $self->envelopes->@*];
}

sub discarded_events ($self) {
  return $self->client_reports->discarded_events;
}

sub clear ($self) {
  $self->envelopes([]);
  $self->client_reports(Sentry::Transport::ClientReports->new);
  return $self;
}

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
sent, after L<Sentry::SDK/"before_send"> and the event processors;
transactions have C<< type => 'transaction' >>. What was dropped instead
(sampling, C<before_send>, C<ignore_errors>...) shows up in
L</discarded_events>.

=head1 ATTRIBUTES

=head2 envelopes

The L<Sentry::Envelope> objects sent, oldest first.

=head1 METHODS

=head2 new

  my $transport = Sentry::Transport::Memory->new;

Dies on unknown attributes.

=head2 send_envelope

Keeps the envelope.

=head2 events

  my $events = $transport->events;

The payloads of the event and transaction items of all envelopes.

=head2 discarded_events

  my $discarded = $transport->discarded_events;
  # [{ reason => 'before_send', category => 'error', quantity => 1 }]

What the SDK discarded instead of sending, as client reports would send it,
sorted by reason and category.

=head2 clear

  $transport->clear;

Forgets the envelopes and the discards.

=cut
