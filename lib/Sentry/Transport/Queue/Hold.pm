package Sentry::Transport::Queue::Hold;
use Sentry::Base -base;

# Released by Sentry::Transport::Queue, which loads this module

has pid       => sub {$$};
has _released => 0;

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->pid;
  return $self;
}

# Sends what was held back once no other hold is left. Idempotent.
sub release ($self) {
  return if $self->_released;
  $self->_released(1);
  Sentry::Transport::Queue->release_hold($self->pid);
  return;
}

# Ends the hold, but leaves sending to the next release, flush or exit
sub release_later ($self) {
  return if $self->_released;
  $self->_released(1);
  Sentry::Transport::Queue->release_hold($self->pid, 0);
  return;
}

# A request ending by an exception still releases its hold. At global
# destruction the END block has sent what could be sent.
sub DESTROY ($self) {
  return if ${^GLOBAL_PHASE} eq 'DESTRUCT';
  local $@ = q{};
  local $! = 0;
  local $?;    ## no critic (Variables::RequireInitializationForLocalVars)
  $self->release;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Queue::Hold - Internal: holds sending until released

=head1 DESCRIPTION

Internal, see L<Sentry::Transport::Queue>. C<release> ends the hold, as
does destroying the object. C<release_later> ends it without sending: the
held envelopes go with the next release, flush or at exit.

=cut
