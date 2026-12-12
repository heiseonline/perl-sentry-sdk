package Sentry::Test;
use Sentry::Internal::Base -base;

use Carp                            qw(croak);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Clock         ();
use Sentry::Scope                   ();
use Sentry::Scope::Context          ();
use Sentry::SDK                     ();
use Sentry::Transport::Memory       ();

has transport =>
  (is => 'lazy', default => sub { Sentry::Transport::Memory->new });

# The options of start win over those of every init, wherever the
# application calls it; $Last_given are the options it gave last, to
# initialize again with. The SDK knows nothing of tests: its init is
# wrapped while this module is loaded, without a frame of its own, so
# that init's croak still blames the application's call.
# Package variables, wrapped once: compiling the module again must not
# wrap the wrapper.
## no critic (Variables::ProhibitPackageVars)
our %Forced;
our $Last_given = {};
our $Wrapped_init;
$Wrapped_init //= do {
  my $init = Sentry::SDK->can('init');
  no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  *Sentry::SDK::init = sub {
    my ($package, $given, @rest) = @_;
    $Last_given = { ($given // {})->%* };
    @_          = ($package, { $Last_given->%*, %Forced }, @rest);
    goto &$init;
  };
};
## use critic

# Forcing the transport reaches inits still to come; initializing again
# with what the application gave last covers one that already happened,
# and creates a client if none did.
sub start ($class, $options = {}) {
  my $self = $class->new;
  %Forced = ($options->%*, transport => $self->transport);
  Sentry::SDK->init($Last_given);
  return $self;
}

# Back to the application's own configuration, as without Sentry::Test
sub stop ($class) {
  %Forced = ();
  Sentry::SDK->init($Last_given);
  return;
}

# A case of its own: what it captured stays in the returned object, the
# scopes it changed do not reach what follows. The scopes before are in
# effect again afterwards; the client is the application's again only
# after stop, which closes the case's.
sub run ($class, $options, $cb) {
  croak 'run needs a hash of options and a code reference'
    if ref $options ne 'HASH' || ref $cb ne 'CODE';

  # Taken out as a whole, not with a token: whatever the case leaves in
  # effect (a token it did not restore, a swap), what follows does not see
  my $global = Sentry::Scope->get_global_scope;
  my $before = Sentry::Scope::Context->swap(Sentry::Scope::Context->active);
  _fresh_scopes();
  my $self  = eval          { $class->start($options) };
  my $ok    = $self && eval { $cb->($self); 1 };
  my $error = $@;

  # A failing clean-up must not hide why the case failed
  my $cleaned = eval {
    Sentry::Scope::Context->swap($before);
    # stop closes the client of the global scope: the case's, not the one
    # before, which start closed
    $global->set_client(Sentry::Scope->replace_global_scope($global)->client);
    $class->stop;
    1;
  };
  die $error if !$ok;
  die $@     if !$cleaned;
  return $self;
}

# Fresh scopes, a new client and nothing captured. Initializing again
# closes the client of the scopes before: what it held goes to the
# transport, before clear.
sub reset ($self) {
  _fresh_scopes();
  Sentry::SDK->init($Last_given);
  return $self->clear;
}

# Fresh scopes in place of those in effect. The client stays, so that the
# next init closes it.
sub _fresh_scopes () {
  my $client = Sentry::Scope->get_global_scope->client;
  Sentry::Scope->reset_scopes;
  Sentry::Scope->get_global_scope->set_client($client);
  return;
}

# A copy: what is sent later must not change what the test holds
sub envelopes ($self) {
  return [$self->transport->envelopes->@*];
}

sub events ($self) {
  return $self->transport->events;
}

sub spans ($self) {
  $self->_send_buffered('span');
  return $self->transport->spans;
}

sub root_spans ($self) {
  $self->_send_buffered('span');
  return $self->transport->root_spans;
}

sub last_root_span ($self) {
  return $self->root_spans->[-1];
}

sub check_ins ($self) {
  return $self->transport->check_ins;
}

# The latest update of each, in the order of their first updates
sub sessions ($self) {
  $self->_send_buffered('sessions');
  my (@order, %latest);
  for my $update ($self->transport->sessions->@*) {
    push @order, $update->{sid} if !$latest{ $update->{sid} };
    $latest{ $update->{sid} } = $update;
  }
  return [@latest{@order}];
}

sub session_aggregates ($self) {
  $self->_send_buffered('sessions');
  return $self->transport->session_aggregates;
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
# Not while a test clock is frozen: then the test says when they are due.
sub _send_buffered ($self, $type) {
  return if Sentry::Internal::Clock::source();
  my $core      = Sentry::Internal::Client::Cores->current;
  my $transport = $core->transport;
  $core->send_buffered($type) if $transport && $transport == $self->transport;
  return;
}

sub attachments ($self, $event) {
  return $self->transport->attachments($event);
}

sub last_event ($self) {
  return $self->events->[-1];
}

# The exception values of an event, as Sentry orders them: the one thrown
# last, its causes before it. Without autovivifying the event.
sub exceptions ($self, @event) {
  return $self->transport->exceptions(@event ? $event[0] : $self->last_event);
}

sub discarded_events ($self) {
  return $self->transport->discarded_events;
}

sub clear ($self) {
  $self->transport->clear;
  return $self;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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

From L</start> on, every client sends to memory instead of Sentry, whenever
and however the application initializes the SDK, before or after L</start>:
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

  # die "Something failed\n" in the action. Project each event on what the
  # test is about and compare the whole list: a failure shows all of it.
  is_deeply [
    map { {
      transaction => $_->{transaction},
      exceptions  => [map { $_->{value} } $sentry->exceptions($_)->@*],
    } } $sentry->events->@*
    ],
    [{ transaction => 'GET /fails', exceptions => ['Something failed'] }];
  is_deeply [map { $_->{name} } $sentry->root_spans->@*], ['GET /fails'];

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
application. L</reset> starts a case afresh, scopes included, and L</run>
does so around a case:

  my $sentry = Sentry::Test->run({ traces_sample_rate => 1 }, sub ($sentry) {
    My::Shop->new->pay(-1);
  });
  is_deeply [map { $_->{type} } $sentry->exceptions->@*],
    ['My::Error::Payment'];

=head2 Comparing whole events

Timestamps and ids differ per run. With L<Sentry::Test::Clock> and
L<Sentry::Test::Ids> they don't, and a test can compare what was sent as a
whole:

  use Sentry::Test::Clock;
  use Sentry::Test::Ids;

  # Before start, which begins the program's session
  my $clock  = Sentry::Test::Clock->freeze(1_767_225_600);
  my $ids    = Sentry::Test::Ids->sequential;
  my $sentry = Sentry::Test->start({ release => 'shop@1' });

  Sentry::SDK->monitor(nightly => sub { $clock->advance(42) });

  my %check_in = (
    check_in_id  => Sentry::Test::Ids->check_in_id(1),
    monitor_slug => 'nightly',
    release      => 'shop@1',
    environment  => 'production',
    contexts => { trace => { trace_id => Sentry::Test::Ids->trace_id(1) } },
  );
  is_deeply $sentry->check_ins, [
    { %check_in, status => 'in_progress' },
    { %check_in, status => 'ok', duration => 42 },
  ];

=head2 Through HTTP

L<Sentry::Test::Server> is a local Sentry for tests of what this module
skips: the way to Sentry, e.g. of a program started by the test, which
reports to the server's DSN.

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
those of every init, e.g. to sample all traces; L</transport> wins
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

=head2 spans, root_spans

  my $spans = $sentry->spans;
  my @names = map { $_->{name} } $sentry->root_spans->@*;

The spans sent (see L<Sentry::SDK/"TRACING">), oldest first, as hashes
like the JSON Sentry receives, with typed attributes, e.g.
C<< { type => 'string', value => 'db' } >>; and those of them that are root
spans (C<is_segment> true): the spans of requests and jobs. Spans still
waiting for their trace to be sent are sent first, as by
L<Sentry::SDK/"flush">.

=head2 last_root_span

  my $request = $sentry->last_root_span;

The root span sent last, C<undef> if none was.

=head2 check_ins

  my $check_ins = $sentry->check_ins;

The check-ins sent (see L<Sentry::SDK/"CRON MONITORING">), oldest first:
those of L<Sentry::SDK/"monitor"> as well as of
L<Sentry::SDK/"capture_check_in">.

=head2 sessions

  Sentry::SDK->close;
  is $sentry->sessions->[0]{status}, 'exited';

The sessions of programs sent (see L<Sentry::SDK/"RELEASE HEALTH">), each
as its latest update says, oldest first. A program's session is sent when
an event changes it, a minute after it started, and once it ended, when
the client closes (L<Sentry::SDK/"close">, a new init, L</stop> or the
end of L</run>). Sends what the client still holds first, unless a
L<Sentry::Test::Clock> is frozen: then it waits until due, as the test
says.

=head2 session_aggregates

  my $aggregates = $sentry->session_aggregates;
  # [{ attrs => { release => ..., environment => ... },
  #    aggregates => [{ started => ..., exited => 2, errored => 1 }] }]

The counts of the request sessions of servers sent, per release,
environment, minute and user (C<did>, if known). Sends the ended sessions
the client still holds first, which it would otherwise count for a minute
(not while a L<Sentry::Test::Clock> is frozen, see L</sessions>).

=head2 feedback

  my $feedback = $sentry->feedback;

The feedback sent (see L<Sentry::SDK/"capture_feedback">), oldest first,
as events with the feedback in C<< contexts->{feedback} >>.

=head2 logs

  Sentry::SDK->logger->info('Order %s placed', [42]);
  is $sentry->logs->[-1]{body}, 'Order 42 placed';

The logs sent (see L<Sentry::SDK/"LOGS">), oldest first, with their
attributes typed as sent, e.g. C<< { type => 'integer', value => 42 } >>.
Sends the logs the client still holds in its batch first, unless a
L<Sentry::Test::Clock> is frozen: then the batch waits until it is due,
which the test tells with C<advance> and C<run_due>, so that a test can see
it not sent yet.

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

=head2 exceptions

  my $exceptions = $sentry->exceptions;            # of the last event
  my $exceptions = $sentry->exceptions($event);

  is_deeply [map { [$_->{type}, $_->{value}] } $sentry->exceptions->@*],
    [['My::Error::Timeout', 'No answer within 5 s']];

The exceptions of an event (by default of L</last_event>) as Sentry gets
them: the exception thrown last, the causes it carried (see
L<Sentry::SDK/"capture_exception">) before it. An empty list for an event
without exception, and for C<undef> (no event sent yet); dies for anything
but a hash, e.g. an index beyond the events.

=head2 envelopes

  my $envelopes = $sentry->envelopes;

All L<Sentry::Envelope> objects sent, oldest first, e.g. to check items
other than events and spans.

=head2 discarded_events

  my $discarded = $sentry->discarded_events;
  # [{ reason => 'before_send', category => 'error', quantity => 1 }]

What the SDK discarded instead of sending (see
L<Sentry::Transport::Memory/"discarded_events">).

=head2 clear

  $sentry->clear;

Forgets what was captured, e.g. between the cases of a test.

=head2 reset

  $sentry->reset;

Starts afresh, as if the test had just begun: fresh scopes (without the
tags, user, breadcrumbs and trace of the cases before), a new client with
the options of the last init and L</start>, and nothing captured. Returns
the object. What the SDK learnt about the process stays, e.g. that it
serves requests (which has it count request sessions instead of one of the
program).

=head2 run

  my $sentry = Sentry::Test->run(\%options, sub ($sentry) { ... });

Runs a case on its own: L</start>s with the options and fresh scopes,
calls the code with the object, and L</stop>s, also if the code dies (which
C<run> then dies with). The scopes in effect before, e.g. with tags of the
test's setup, are not the case's, and are in effect again afterwards,
whatever the case left in effect. Returns the object, with what was
captured: everything the client still held as well, sent when L</stop>
closed it, e.g. logs and the program's session.

Not within L</start> and L</stop>: C<run> stops capturing at its end.

=head1 SEE ALSO

L<Sentry::Test::Clock>, L<Sentry::Test::Ids>, L<Sentry::Test::Server>,
L<Sentry::SDK>, L<Sentry::Transport::Memory>

=cut
