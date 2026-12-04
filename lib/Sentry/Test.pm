package Sentry::Test;
use Sentry::Base -base;

use Sentry::Options           ();
use Sentry::SDK               ();
use Sentry::Transport::Memory ();

has transport => sub { Sentry::Transport::Memory->new };

# Forcing the transport reaches inits still to come, wherever the
# application calls them; initializing again with what it gave last covers
# one that already happened, and creates a client if none did.
sub start ($class, $options = {}) {
  my $self = $class->new;
  Sentry::Options->force({ $options->%*, transport => $self->transport });
  Sentry::SDK->init(Sentry::Options->last_given);
  return $self;
}

# Back to the application's own configuration, as without Sentry::Test
sub stop ($class) {
  Sentry::Options->force({});
  Sentry::SDK->init(Sentry::Options->last_given);
  return;
}

sub envelopes ($self) {
  return $self->transport->envelopes;
}

sub events ($self) {
  return $self->transport->events;
}

sub transactions ($self) {
  return $self->transport->transactions;
}

sub feedback ($self) {
  return $self->transport->feedback;
}

sub logs ($self) {
  $self->_send_buffered('log');
  return $self->transport->logs;
}

sub metrics ($self) {
  $self->_send_buffered('trace_metric');
  return $self->transport->metrics;
}

# Logs and metrics wait in the client for their batch. Only those of a
# client sending here: after stop, the application's would go to Sentry.
sub _send_buffered ($self, $type) {
  my $client = Sentry::SDK->get_client;
  $client->send_buffered($type)
    if $client->can('transport') && $client->transport == $self->transport;
  return;
}

sub attachments ($self, $event) {
  return $self->transport->attachments($event);
}

sub last_event ($self) {
  return $self->events->[-1];
}

sub discarded_events ($self) {
  return $self->transport->discarded_events;
}

sub clear ($self) {
  $self->transport->clear;
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Test - Captures what an application sends to Sentry, for its tests

=head1 SYNOPSIS

  use Test::More;
  use Sentry::Test;

  my $sentry = Sentry::Test->start;

  My::App->new->run;    # however it initializes the SDK

  is $sentry->last_event->{message}, 'Payment failed';
  is_deeply $sentry->discarded_events, [];
  $sentry->clear;

=head1 DESCRIPTION

Like the test helpers of sentry-python and sentry-ruby: from
L</start> on, every client sends to memory instead of Sentry, whenever and
however the application initializes the SDK, before or after L</start>:
with L<Sentry::SDK::Auto>, its own L<Sentry::SDK/"init">, the options of
L<Mojolicious::Plugin::SentrySDK>, L<Plack::Middleware::SentrySDK> or
L<CGI::Application::Plugin::Sentry>, or in a hook running only when a
server starts. Even without DSN, as in most test environments.

Nothing is sent over the network, and nothing in the background: what the
SDK sends is there as soon as the code reporting it returned. Events are
kept as they would be sent: after sampling, L<Sentry::SDK/"before_send">,
the event processors and scrubbing. What was dropped instead shows up in
L</discarded_events>.

Only the process calling L</start> captures: events of forked children,
e.g. workers of a preforking server, are lost. Test the application in
the test's process, as L<Test::Mojo> and L<Plack::Test> do by default.

Don't replace the client or mock L<Sentry::SDK> methods instead: a mock
returning nothing where the SDK expects an event id, or lacking methods the
SDK calls, breaks in ways the real client never does.

=head1 EXAMPLES

=head2 Test::Mojo

  use Test::More;
  use Test::Mojo;
  use Sentry::Test;

  my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
  my $t      = Test::Mojo->new('MyApp');

  $t->get_ok('/fails')->status_is(500);

  # die "Something failed\n" in the action
  is_deeply [map { $_->{exception}{values}[-1]{value} } $sentry->events->@*],
    ['Something failed'];
  is_deeply [map { $_->{transaction} } $sentry->transactions->@*],
    ['GET /fails'];

=head2 Plack::Test

  use Test::More;
  use Plack::Test;
  use Plack::Util;
  use HTTP::Request::Common qw(GET);
  use Sentry::Test;

  my $sentry = Sentry::Test->start;
  my $test   = Plack::Test->create(Plack::Util::load_psgi('app.psgi'));

  is $test->request(GET '/fails')->code, 500;
  is scalar $sentry->events->@*, 1;

=head2 Test::More with several cases

  my $sentry = Sentry::Test->start;

  subtest 'reports a failed payment' => sub {
    $sentry->clear;
    My::Shop->new->pay(-1);
    is $sentry->last_event->{level}, 'error';
  };

  subtest 'reports nothing for a valid payment' => sub {
    $sentry->clear;
    My::Shop->new->pay(1);
    is_deeply $sentry->envelopes, [];
  };

The scopes are not reset between cases: tags, the user or breadcrumbs the
application set outside of a request scope stay, as they would in the
application.

=head1 ATTRIBUTES

=head2 transport

The L<Sentry::Transport::Memory> the clients send to.

=head1 METHODS

=head2 start

  my $sentry = Sentry::Test->start;
  my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });

Starts capturing: initializes the SDK again with the options of the last
L<Sentry::SDK/"init"> (none if it was not initialized yet), and makes this
and every later init send to L</transport>. The options given win over
those of every init, e.g. to sample all transactions; L</transport> wins
over all.

Calling it again starts capturing afresh, into a new transport.

Initializing again closes the client the application initialized before,
which sends what that client still holds (see L<Sentry::SDK/"close">):
with a DSN in the environment, e.g. through L<Sentry::SDK::Auto>, to
Sentry.

=head2 stop

  Sentry::Test->stop;

Stops capturing: initializes the SDK again with the options of the last
L<Sentry::SDK/"init">, without those of L</start>.

=head2 events

  my $events = $sentry->events;

The errors and messages sent, oldest first, as hashes like the JSON Sentry
receives.

=head2 transactions

  my $transactions = $sentry->transactions;

The transactions sent, oldest first.

=head2 feedback

  my $feedback = $sentry->feedback;

The feedback sent (see L<Sentry::SDK/"capture_feedback">), oldest first,
as events with the feedback in C<< contexts->{feedback} >>.

=head2 logs

  Sentry::SDK->logger->info('Order %s placed', [42]);
  is $sentry->logs->[-1]{body}, 'Order 42 placed';

The logs sent (see L<Sentry::SDK/"LOGS">), oldest first, with their
attributes typed as sent, e.g. C<< { type => 'integer', value => 42 } >>.
Sends the logs the client still holds in its batch first.

=head2 metrics

  my $metrics = $sentry->metrics;

The metric values sent (see L<Sentry::SDK/"METRICS">), like L</logs>.

=head2 attachments

  my $attachments = $sentry->attachments($sentry->last_event);
  is $attachments->[0]{filename}, 'payload.json';

The attachments sent with an event of L</events> or L</feedback>: their
C<filename>, C<content_type>, C<attachment_type> (if set) and C<bytes>.

=head2 last_event

  my $event = $sentry->last_event;

The error or message sent last, C<undef> if none was.

=head2 envelopes

  my $envelopes = $sentry->envelopes;

All L<Sentry::Envelope> objects sent, oldest first, e.g. to check items
other than events and transactions.

=head2 discarded_events

  my $discarded = $sentry->discarded_events;
  # [{ reason => 'before_send', category => 'error', quantity => 1 }]

What the SDK discarded instead of sending (see
L<Sentry::Transport::Memory/"discarded_events">).

=head2 clear

  $sentry->clear;

Forgets what was captured, e.g. between the cases of a test.

=head1 SEE ALSO

L<Sentry::SDK>, L<Sentry::Transport::Memory>

=cut
