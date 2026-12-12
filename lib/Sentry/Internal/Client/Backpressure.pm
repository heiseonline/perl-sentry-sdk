package Sentry::Internal::Client::Backpressure;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type    qw(instance_of);
use List::Util                qw(min);
use Sentry::Internal::Clock   ();
use Sentry::Internal::Logger  qw(logger);
use Sentry::Internal::Process ();
use Sentry::Internal::Try     qw(try_catch);

# The health check monitor of backpressure handling, without a thread: the
# transport's health is checked when the factor is asked for, i.e. when a
# root span is sampled, at most once per interval. While unhealthy, the
# factor grows by one per check, else it drops back to 0. The first check
# is right away: short-lived workers (e.g. with a request limit) would
# hardly get past it otherwise. A forked child (a prefork worker) starts
# afresh: it judges a transport of its own.
# Spec: telemetry/traces/backpressure/#health-check-monitor

use constant MAX_DOWNSAMPLE_FACTOR => 10;

has transport => (isa     => instance_of('Sentry::Transport'));
has interval  => (default => 10);                                 # seconds

has _factor     => (is => 'rw', default => 0);
has _checked_at => (is => 'rw');                                  # monotonic
has _owner      => (is => 'rw');    # see Sentry::Internal::Process->id

# Sample rates are divided by 2 to the power of it
sub downsample_factor ($self) {
  $self->_owner(Sentry::Internal::Process->id)->_factor(0)->_checked_at(undef)
    if !Sentry::Internal::Process->owns($self->_owner);
  my $now        = Sentry::Internal::Clock::monotonic();
  my $checked_at = $self->_checked_at;
  $self->_checked_at($now)->_adjust($self->_is_healthy)
    if !defined $checked_at || $now >= $checked_at + $self->interval;
  return $self->_factor;
}

# A transport failing to tell is taken as healthy: backpressure handling
# must not cost the application its traces by itself
sub _is_healthy ($self) {
  return try_catch(
    sub { !!$self->transport->is_healthy },
    sub ($error) {
      logger->error("Checking the transport's health failed: $error",
        __PACKAGE__);
      return !!1;
    }
  );
}

sub _adjust ($self, $healthy) {
  my $factor = $self->_factor;
  if ($healthy) {
    logger->log('Health check positive, reverting to normal sampling',
      __PACKAGE__)
      if $factor;
    $self->_factor(0);
    return;
  }

  $factor = min($factor + 1, MAX_DOWNSAMPLE_FACTOR);
  logger->log("Health check negative, downsampling with a factor of $factor",
    __PACKAGE__);
  $self->_factor($factor);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Backpressure - Internal: samples fewer traces while the transport is unhealthy

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
backpressure handling of L<Sentry::SDK/"enable_backpressure_handling">, the
health check monitor of
L<backpressure|https://develop.sentry.dev/sdk/telemetry/traces/backpressure/#health-check-monitor>:
when asked for the downsample factor, at first and then at most every 10
seconds, it checks L<Sentry::Transport/"is_healthy">. Each negative check
raises the factor by one, up to 10; a positive one resets it to 0. Root
spans are sampled with their rate divided by 2 to the power of the factor.

=cut
