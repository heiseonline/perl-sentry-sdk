package Sentry::Internal::Transport::Routes;
use Sentry::Internal::Base -base;

use List::Util                                 qw(all first sum0);
use Sentry::Internal::Deadline                 ();
use Sentry::Envelope                           ();
use Sentry::Internal::Logger                   qw(logger);
use Sentry::Internal::Transport::ClientReports qw(BUFFER_OVERFLOW);
use Sentry::Internal::Transport::Protocol      ();
use Sentry::Internal::Type                     qw(instance_of);

# The ways the envelopes of a Sentry::Transport::Http take to Sentry, by
# preference. Each envelope is offered to them in order: the first open
# route takes it.
#
#   event_loop      in the background of a running Mojo::IOLoop
#   sender_process  handed to the sender process of this process
#   held_queue      held back while a request runs
#   inline          posted while the caller waits
#
# Whichever route it takes, the protocol is the same
# (Sentry::Internal::Transport::Protocol). The routes are these four, by
# name: a flush and a disconnect go through them in an order of their own.

# logs.mdx, buffering: the logs waiting in this process, held back, handed
# over (also those the sender process batches) or pending, at most. With
# the up to 99 the client buffers until it has a batch of 100, below the
# spec's 1000.
use constant _MAX_WAITING_LOGS => 900;

has protocol =>
  (required => 1, isa => instance_of('Sentry::Internal::Transport::Protocol'));

has event_loop => (
  required => 1,
  isa      => instance_of('Sentry::Internal::Transport::Route::EventLoop')
);
has sender_process => (
  required => 1,
  isa      => instance_of('Sentry::Internal::Transport::Route::SenderProcess')
);
has held_queue => (
  required => 1,
  isa      => instance_of('Sentry::Internal::Transport::Route::HeldQueue')
);
has inline => (
  required => 1,
  isa      => instance_of('Sentry::Internal::Transport::Route::Inline')
);

has _all => (
  is      => 'lazy',
  default => sub ($self) {
    [map { $self->$_ } qw(event_loop sender_process held_queue inline)];
  }
);

# What the sender process left goes another route
has _without_sender => (
  is      => 'lazy',
  default => sub ($self)
  { [grep { $_ != $self->sender_process } $self->_all->@*] }
);

# Those that send without holding back or handing over
has _posting => (
  is      => 'lazy',
  default => sub ($self) { [grep { $_->posts } $self->_all->@*] }
);

# While sending_by runs: the Sentry::Internal::Deadline sending ends by
has 'send_by';

sub send ($self, @envelopes) {
  $self->_offer($self->_all, $_) for @envelopes;
  return;
}

# Sends without holding back or handing over, the request ending by
# $deadline (a Sentry::Internal::Deadline) at the latest. For
# Sentry::Internal::Transport::Queue, which held it back.
sub send_now ($self, $envelope, $deadline = undef) {
  my $route = first { $_->is_open($self) } $self->_posting->@*;
  $route->post($envelope, $self, $deadline);
  return;
}

# For Sentry::Internal::Transport::Queue: how long sending what it held
# back may take
sub request_timeout ($self) {
  return $self->protocol->http_timeout;
}

# The last route takes what the others decline
sub _offer ($self, $routes, $envelope) {
  my $logs;
  for my $route ($routes->@*) {
    next if !$route->is_open($self);
    $logs //= Sentry::Internal::Transport::Protocol->logs_in($envelope);
    return $self->_drop_logs($envelope, $route)
      if $logs && $self->_waiting_logs + $logs > _MAX_WAITING_LOGS;
    $self->_send_left if $route->posts;
    my $taken = $route->offer($envelope, $self);
    $self->settle if $route == $self->sender_process;
    return        if $taken;
  }
  return;
}

# What a flush left for lack of time goes first, as long as the request of
# the envelope may take
sub _send_left ($self) {
  my $held = $self->held_queue;
  $held->drain(Sentry::Internal::Deadline->after($self->protocol->http_timeout))
    if $held->holds_any;
  return;
}

sub _waiting_logs ($self) {
  return $self->protocol->pending_logs + sum0 map { $_->waiting_logs }
    $self->_all->@*;
}

sub _drop_logs ($self, $envelope, $route) {
  logger->warn(
    'Too many logs '
      . $route->waiting
      . ', dropping '
      . Sentry::Internal::Transport::Protocol->describe($envelope),
    __PACKAGE__
  );
  $self->protocol->record_lost(BUFFER_OVERFLOW, $envelope);
  return;
}

# Records what the sender process lost, and sends what it did not get.
# $process: the one of these routes by default.
sub settle ($self, $process = $self->sender_process->existing) {
  return if !$process;
  $self->_offer($self->_without_sender, $_)
    for $self->sender_process->leftovers($process);
  return;
}

# What $code sends ends by $deadline, a Sentry::Internal::Deadline. What it
# leaves no time for is held back like during a request.
sub sending_by ($self, $deadline, $code) {

  # Restored also if $code dies
  ## no critic (Variables::ProhibitLocalVars)
  local $self->{send_by}
    = Sentry::Internal::Deadline->earliest($self->send_by, $deadline);
  ## use critic
  return $code->();
}

# Whether the route envelopes take now counts the sessions items itself
sub aggregates_sessions ($self) {
  return (first { $_->is_open($self) } $self->_all->@*)->aggregates_sessions;
}

sub is_healthy ($self) {
  return all { $_->is_healthy } $self->_all->@*;
}

# The sender process ends once it has sent what it got; the next envelope
# starts a new one
sub disconnect ($self) {
  my $process = $self->sender_process->existing or return;
  $process->stop;
  $self->settle($process);
  return;
}

# Held back envelopes first, then the client report and the sender
# process, then what that left, then whatever is pending in the
# background, by $deadline. Returns whether all was sent.
sub flush ($self, $deadline) {
  return $self->sending_by(
    $deadline,
    sub {
      $self->held_queue->drain($deadline);
      my $handed_over = $self->_flush_sender_process($deadline);

      # What the sender process left took the routes open now, which hold
      # it back during a request: sent too, or flush did not send all
      my $drained = $self->held_queue->drain($deadline);

      # Every delivery waits, also after another one gave up
      my @flushed
        = map { $_->flush($deadline) } $self->protocol->deliveries->@*;
      return !!($drained && $handed_over && all {$_} @flushed);
    }
  );
}

# A sender that is not running is not started for the client report
sub _flush_sender_process ($self, $deadline) {
  my $route    = $self->sender_process;
  my $protocol = $self->protocol;
  my $process  = $route->existing;

  # One stopped before it was ready may still tell whether it takes what
  # it got: waiting for it comes last
  if (!$process || !$process->is_running) {
    $self->settle($process)                  if $process;
    $protocol->send_client_report($deadline) if !$deadline->has_passed;
    my $told = !$process || $process->flush($deadline);
    $self->settle($process) if $process;
    return $told;
  }
  $self->settle($process);
  my $report = Sentry::Envelope->new;
  $protocol->add_client_report($report, 1);
  if ($report->items->@*) {
    my $taken = $route->is_open($self) && $route->offer($report, $self);
    $self->settle($process);
    $self->send_now($report) if !$taken;
  }
  my $handed_over = $process->flush($deadline);
  $self->settle($process);
  return $handed_over;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Routes - Internal: the ways envelopes take to Sentry

=head1 DESCRIPTION

Internal, see L<Sentry::Transport::Http>.

=cut
