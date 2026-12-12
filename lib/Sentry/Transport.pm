package Sentry::Transport;
use Sentry::Internal::Base -base;

use Sentry::Internal::DataCategory             ();
use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::Process                  ();
use Sentry::Internal::Transport::ClientReports ();

# The discards of this transport; transports sharing state with others of
# the process override it
has client_reports => (
  is      => 'rw',
  default => sub { Sentry::Internal::Transport::ClientReports->new }
);

sub from_options ($class, $options) {
  return $class->new;
}

# Every transport implements it: init refuses one that does not
sub send_envelope ($self, $envelope) {
  die ref($self) . " does not implement send_envelope\n";
}

# Several envelopes at once, e.g. those held back until a request ended
sub send_envelopes ($self, @envelopes) {
  $self->send_envelope($_) for @envelopes;
  return;
}

sub flush ($self, $timeout = undef) {
  return 1;
}

# What $code sends ends by $deadline (a Sentry::Internal::Deadline); a
# transport that sends right away has nothing to hold back
sub sending_by ($self, $deadline, $code) {
  return $code->();
}

# Seconds the request of one envelope may take, if the transport knows
sub request_timeout ($self) {
  return undef;
}

# Closes what it keeps open for the next envelope, e.g. before a server
# forks its workers
sub disconnect ($self) {
  return;
}

# Whether it counts the sessions items it gets and sends them in its own
# time, so that the client hands them over at once
sub aggregates_sessions ($self) {
  return !!0;
}

# For backpressure handling (see Sentry::Internal::Client::Backpressure)
sub is_healthy ($self) {
  return !!1;
}

# Transports applications write get the category as string, as Sentry
# does; the SDK counts known ones only. One warning per category: a
# transport may lose such data with every event.
{
  my %warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::Transport: unknown data categories warned about',
    sub { %warned = () }
  );

  sub record_lost_event ($self, $reason, $category, $quantity = 1) {
    my $known = Sentry::Internal::DataCategory->parse($category);
    if (!$known) {
      $category //= 'undef';
      logger->warn("Ignoring discarded data of unknown category $category")
        if !$warned{$category}++;
      return;
    }
    $self->client_reports->record($reason, $known, $quantity);
    return;
  }
}

sub record_lost_item ($self, $reason, $item) {
  $self->client_reports->record_item($reason, $item);
  return;
}

sub record_lost_envelope ($self, $reason, $envelope) {
  $self->client_reports->record_envelope($reason, $envelope);
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Transport - Base class of the transports sending envelopes to Sentry

=head1 SYNOPSIS

  package My::Transport;
  use parent 'Sentry::Transport';
  use feature 'signatures';

  sub send_envelope ($self, $envelope) {
    my $bytes = $envelope->serialize;
    ...
  }

  # elsewhere
  Sentry::SDK->init({ dsn => ..., transport => 'My::Transport' });

=head1 DESCRIPTION

A transport takes envelopes (L<Sentry::Envelope>) from the client and
delivers them. The default is L<Sentry::Transport::Http>;
L<Sentry::Transport::Memory> keeps them for tests. Pass a class name or an
instance as the option C<transport> of L<Sentry::SDK/"init"> to use another
one.

Transports must not die: whatever goes wrong while sending is logged and the
envelope is recorded as lost.

=head1 ATTRIBUTES

=head2 client_reports

The L<client reports|https://develop.sentry.dev/sdk/telemetry/client-reports/>
of the transport: what was discarded, why, and how much. A
C<Sentry::Internal::Transport::ClientReports> object (internal).

=head1 METHODS

=head2 from_options

  my $transport = My::Transport->from_options($options);

Creates the transport for the options of the client, a L<Sentry::Options>,
when the option C<transport> is a class name. The default calls C<new> without
arguments.

L<Sentry::SDK/"init"> calls it: if it dies, the SDK warns and stays off.
Servers often call C<init> before forking their workers, so a transport
should open connections or start processes on the first envelope, not
here.

=head2 send_envelope

  $transport->send_envelope($envelope);

Sends the envelope. Every transport implements it: L<Sentry::SDK/"init">
dies with a transport class (or instance) that does not.

=head2 send_envelopes

  $transport->send_envelopes(@envelopes);

Sends several envelopes, by default one after the other.

=head2 flush

  my $all_sent = $transport->flush($timeout);

Waits up to C<$timeout> seconds until the envelopes sent in the background
are delivered and returns whether all were. The default returns true.

=head2 sending_by

  $transport->sending_by($deadline, sub { ... });

Runs the code, whose envelopes should be sent by C<$deadline>, a
C<Sentry::Internal::Deadline>; returns what the code returns.
L<Sentry::Client/"flush"> sends what is buffered within it. The default
just runs the code: right for transports that send at once or hand
envelopes over without waiting.

=head2 request_timeout

  my $seconds = $transport->request_timeout;

Seconds the request of one envelope may take, or C<undef> if the
transport does not know (the default). The SDK sends envelopes held back
during a request for about that long after the request.

=head2 disconnect

  $transport->disconnect;

Closes the connections or processes the transport keeps for the next
envelope; the next envelope opens them again. Called e.g. before a server
forks its workers, which would otherwise share them. The default does
nothing.

=head2 is_healthy

  my $healthy = $transport->is_healthy;

Whether the transport keeps up with sending. While it does not, the SDK
samples fewer traces (see L<Sentry::SDK/"enable_backpressure_handling"> and
L<backpressure|https://develop.sentry.dev/sdk/telemetry/traces/backpressure/>).
It is asked at most every 10 seconds, when a root span starts, so it must
be cheap and must not wait. The default returns true.

=head2 aggregates_sessions

  my $aggregates = $transport->aggregates_sessions;

Whether the transport counts the C<sessions> items it gets and sends them
in its own time (e.g. once a minute), so that the client hands over the
sessions of requests as they end instead of collecting them for a minute
itself. The default returns false.

=head2 record_lost_event

  $transport->record_lost_event($reason, $category, $quantity);

Records discarded events for the client reports: the reason (e.g.
C<before_send>), the data category as string (e.g. C<error>, C<span>,
C<log_item>) and their number (default 1). A category Sentry does not
know is ignored with a warning.

=head2 record_lost_item, record_lost_envelope

  $transport->record_lost_item($reason, $item);
  $transport->record_lost_envelope($reason, $envelope);

Records the content of an envelope item or of all items of an envelope as
discarded. A span item counts its spans.

=head1 SEE ALSO

L<Sentry::Transport::Http>, L<Sentry::Transport::Memory>

=cut
