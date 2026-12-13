package Sentry::Internal::Transport::Queue::Hold;
use Sentry::Internal::Base -base;

use Sentry::Internal::Process ();

# Released by Sentry::Internal::Transport::Queue, which loads this module

# A forked child must not release the hold of its parent's request
has owner => (is => 'lazy', default => sub { Sentry::Internal::Process->id });
has _released => (is => 'rw', default => false);

sub new($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->owner;
  return $self;
}

# Sends what was held back once no other hold is left. Idempotent. %args:
# before_response (see Sentry::Internal::Transport::Queue/release_hold).
sub release($self, %args) {
  return if $self->_released;
  $self->_released(true);
  Sentry::Internal::Transport::Queue->release_hold($self->owner, %args);
  return;
}

# A request ending by an exception still releases its hold. At global
# destruction the END block has sent what could be sent.
sub DESTROY($self) {
  return if ${^GLOBAL_PHASE} eq 'DESTRUCT';
  local $@ = q{};
  local $! = 0;
  local $?; ## no critic (Variables::RequireInitializationForLocalVars)
  $self->release;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Queue::Hold - Internal: holds sending until released

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Transport::Queue>. C<release> ends the hold, as
does destroying the object.

=cut
