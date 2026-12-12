package Sentry::Internal::Process::Value;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type qw(CODE);
# Made by Sentry::Internal::Process->per_process, which loads this module

has build  => (required => 1, isa => CODE);
has let_go => (isa      => CODE);

sub get ($self) {
  Sentry::Internal::Process->detect_fork;
  return $self->{value} if exists $self->{value};
  return $self->{value} = $self->build->();
}

# Drops the value without letting go of it: the next get builds it anew
sub clear ($self) {
  delete $self->{value};
  return $self;
}

# Called by Sentry::Internal::Process when the value is dropped (in a forked
# child, the parent's): the value, if any
sub take ($self) {
  return exists $self->{value} ? delete $self->{value} : ();
}

sub release ($self, $value) {
  $self->let_go->($value) if $self->let_go;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Process::Value - Internal: a value of the process, rebuilt in a forked child

=head1 DESCRIPTION

Internal, see L<Sentry::Internal::Process/"per_process">.

=head2 get

The value of this process, built when first asked for.

=head2 take, release

Called by L<Sentry::Internal::Process> when the value is dropped, in a forked
child or by C<reset_for_tests>: C<take> drops the value and returns it
(nothing if there was none), C<release> later gives it to C<let_go>, if
that is set.

=head2 clear

Drops the value without calling C<let_go>: the next L</get> builds it
anew.

=cut
