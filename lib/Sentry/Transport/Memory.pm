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

A L<Sentry::Transport> for tests of applications: it sends nothing and
keeps the envelopes. No DSN is needed when a transport is passed.

=head1 TESTING AN APPLICATION

This is the supported way to check what an application reports to Sentry.
Pass a memory transport as option C<transport> wherever the application
initializes the SDK, e.g. through the configuration of a Mojolicious
application that hands its C<sentry> section to
L<Mojolicious::Plugin::SentrySDK>:

  use Test::More;
  use Test::Mojo;
  use Sentry::Transport::Memory;

  my $transport = Sentry::Transport::Memory->new;
  my $t = Test::Mojo->new('MyApp',
    { sentry => { transport => $transport, traces_sample_rate => 1 } });

  $t->get_ok('/fails')->status_is(500);

  my ($error) = grep { !$_->{type} } $transport->events->@*;
  is $error->{exception}{values}[-1]{value}, "Something failed\n";
  is_deeply $transport->discarded_events, [];

  $transport->clear;    # before the next test

Events are kept as they would be sent, after L<Sentry::SDK/"before_send">
and the event processors; transactions have C<< type => 'transaction' >>.
What was dropped instead (sampling, C<before_send>, C<ignore_errors>...)
shows up in L</discarded_events>.

For a L<CGI::Application>, pass the transport in the C<sentry_options>
parameter (see L<CGI::Application::Plugin::Sentry>) or call
C<< Sentry::SDK->init({ transport => $transport }) >> in the test, without
DSN in the environment.

Don't replace the client or mock L<Sentry::SDK> methods for this: a mock
returning nothing where the SDK expects an event id, or lacking methods the
SDK calls, breaks in ways the real client never does.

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
