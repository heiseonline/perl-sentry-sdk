package Sentry::Internal::Process::Value;
use Sentry::Internal::Base -base;

# Made by Sentry::Internal::Process->per_process, which loads this module

has build     => sub { die 'build is required' };
has inherited => undef;

sub get ($self) {
  Sentry::Internal::Process->detect_fork;
  return $self->{value} if exists $self->{value};
  return $self->{value} = $self->build->();
}

# For tests: the next get builds it anew
sub clear ($self) {
  delete $self->{value};
  return $self;
}

# Called by Sentry::Internal::Process in a forked child: the parent's value, if any
sub take_inherited ($self) {
  return exists $self->{value} ? delete $self->{value} : ();
}

sub let_go ($self, $inherited) {
  $self->inherited->($inherited) if $self->inherited;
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

=head2 take_inherited, let_go

Called by L<Sentry::Internal::Process> in a forked child: drops the parent's value
and returns it (nothing if there was none), and later gives it to
C<inherited>, if that is set.

=head2 clear

Drops the value without calling C<inherited>, for tests: the next L</get>
builds it anew.

=cut
