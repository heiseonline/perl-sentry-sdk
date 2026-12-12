package Sentry::Internal::Steps;
use Sentry::Internal::Base -base;

use Carp                  qw(croak);
use Sentry::Internal::Try qw(try_catch);

# Named steps that run by priority, the lowest first, those of the same
# priority in the order of their registration: an order that does not
# depend on the order modules happen to be loaded in. For what the SDK
# does at exit (Sentry::Internal::AtExit) and in a forked child (Sentry::Internal::Process).

# What the croak messages call a step, e.g. "exit step"
has kind => (default => 'step');

# [priority, name, code], in the order they run
has _steps => (is => 'rw', default => sub { [] });

# A step of the same name replaces the one registered before
sub register ($self, $priority, $name, $code) {
  my $kind = $self->kind;
  croak "The priority of the $kind $name is no integer"
    if !defined $priority || $priority !~ /\A-?\d+\z/;
  croak "The $kind $name is no code reference" if ref $code ne 'CODE';

  my @kept = grep { $_->[1] ne $name } $self->_steps->@*;
  my $at   = grep { $_->[0] <= $priority } @kept;
  splice @kept, $at, 0, [$priority, $name, $code];
  $self->_steps(\@kept);
  return $self;
}

# The names of the steps, in the order they run
sub names ($self) {
  return map { $_->[1] } $self->_steps->@*;
}

# A failing step does not keep the others from running: $on_error is
# called with its name and error instead
sub run ($self, $on_error) {
  for my $step ($self->_steps->@*) {
    my (undef, $name, $code) = $step->@*;
    try_catch($code, sub ($error) { $on_error->($name, $error) });
  }
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Steps - Internal: named steps run in a fixed order

=head1 SYNOPSIS

  my $steps = Sentry::Internal::Steps->new(kind => 'exit step');
  $steps->register(100, 'My::Integration', sub { ... });
  $steps->run(sub ($name, $error) { warn "$name failed: $error" });

=head1 DESCRIPTION

Internal; may change without notice. The steps of L<Sentry::Internal::AtExit> and
L<Sentry::Internal::Process>: they run by priority, the lowest first, those of the
same priority in the order they were registered.

=head1 METHODS

=head2 register

  $steps->register($priority, $name, $code);

Registers C<$code> with C<$priority>, an integer, under C<$name>; a step of
the same name is replaced. Croaks on a priority that is no integer and on
code that is no code reference.

=head2 names

The names of the steps, in the order they run.

=head2 run

  $steps->run(sub ($name, $error) { ... });

Runs the steps. One that dies does not keep the others from running: the
callback gets its name and error.

=cut
