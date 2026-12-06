package Sentry::Internal::Transport::Queue;
use Sentry::Internal::Base;

use Sentry::Internal::Deadline                 ();
use Sentry::Internal::Logger                   qw(logger);
use List::Util                                 qw(sum0);
use Sentry::Internal::Process                  ();
use Sentry::Internal::Transport::Protocol      ();
use Sentry::Internal::Transport::Queue::Hold   ();
use Sentry::Internal::Transport::SenderProcess ();
use Sentry::Internal::Try                      qw(try_catch);

# Envelopes held back while a request runs, so that the application does not
# wait for Sentry before it has answered. Process-wide: a framework plugin
# holds sending for the request, whichever client captures during it. A
# forked child starts with an empty queue: the parent sends its envelopes
# itself.

my $Holds = 0;
my @Queued;    # [transport, envelope, logs in it], oldest first

Sentry::Internal::Process->register_reset(
  Sentry::Internal::Process::RESET_TELEMETRY,
  __PACKAGE__,
  sub {
    $Holds  = 0;
    @Queued = ();
  }
);

# Returns a Sentry::Internal::Transport::Queue::Hold. Sending is held until all holds
# of the process are released.
sub hold ($class) {
  Sentry::Internal::Process->detect_fork;
  $Holds++;
  return Sentry::Internal::Transport::Queue::Hold->new;
}

sub is_held ($class) {
  Sentry::Internal::Process->detect_fork;
  return $Holds > 0;
}

sub size ($class) {
  Sentry::Internal::Process->detect_fork;
  return scalar @Queued;
}

# The logs in the queued envelopes
sub logs ($class) {
  Sentry::Internal::Process->detect_fork;
  return sum0 map { $_->[2] } @Queued;
}

# Returns false if the queue is full. $transport needs send_now.
sub add ($class, $transport, $envelope, $limit) {
  Sentry::Internal::Process->detect_fork;
  return 0 if @Queued >= $limit;
  push @Queued,
    [
      $transport, $envelope,
      Sentry::Internal::Transport::Protocol->logs_in($envelope)
    ];
  return 1;
}

# Called by Sentry::Internal::Transport::Queue::Hold. Waiting for Sentry after the
# response is fine, but not for long: no request starts after the timeout of
# one request. Before the response (with before_response, e.g. the error
# page of a request that died waits), the requests also end by then. What is
# left goes with the next release, flush or at exit.
sub release_hold ($class, $owner, %args) {
  return if !Sentry::Internal::Process->owns($owner) || $Holds == 0;
  return if --$Holds;

  my $budget = _first_transport_timeout();
  $class->drain(
    defined $budget ? Sentry::Internal::Deadline->after($budget) : undef,
    !!$args{before_response});

  # What the sender process's socket did not take at once
  Sentry::Internal::Transport::SenderProcess->pump_all;
  return;
}

sub _first_transport_timeout () {
  my $transport = (($Queued[0] // [])->[0]) or return undef;
  return $transport->can('http_timeout') ? $transport->http_timeout : undef;
}

# Sends the queued envelopes in order, those with events first (see
# Sentry::Envelope's has_event). No new request is started after $until (a
# Sentry::Internal::Deadline, undef: none); with $bound, requests must also end by
# then. Returns whether the queue is empty.
sub drain ($class, $until = undef, $bound = 1) {
  Sentry::Internal::Process->detect_fork;
  my %has_event = map { ($_ => $_->[1]->has_event) } @Queued;
  @Queued
    = ((grep { $has_event{$_} } @Queued), (grep { !$has_event{$_} } @Queued));
  while (@Queued) {
    last if $until && $until->has_passed;
    my ($transport, $envelope) = (shift @Queued)->@*;
    try_catch(
      sub { $transport->send_now($envelope, $bound ? $until : undef) },
      sub ($error) { logger->error("Sending a held envelope failed: $error") }
    );
  }
  return !@Queued;
}

# For tests: forgets everything this process holds
sub reset_all ($class) {
  $Holds  = 0;
  @Queued = ();
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Queue - Internal: envelopes held back until a request has ended

=head1 SYNOPSIS

  my $hold = Sentry::Internal::Transport::Queue->hold;
  ...    # events captured meanwhile are queued, unless sent in the background
  $hold->release;    # sends them, also when $hold goes out of scope

=head1 DESCRIPTION

Internal. Framework plugins hold sending while a request runs, so that
L<Sentry::Transport::Http> sends the request's events after the response
instead of making the application wait for Sentry before it answers. The
queue is process-wide and empty in a forked child.

=cut
