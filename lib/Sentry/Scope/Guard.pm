package Sentry::Scope::Guard;
use Mojo::Base -base, -signatures;

# Returned by Sentry::Scope->enter_isolation_scope

has 'id';

sub leave ($self) {
  Sentry::Scope->leave_isolation_scope($self);
  return;
}

# A unit of work that ends without leaving (e.g. a request dying in a hook)
# must not leave its scopes in effect for the next one
sub DESTROY ($self) {
  return if ${^GLOBAL_PHASE} eq 'DESTRUCT';
  $self->leave;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Scope::Guard - Leaves scopes entered by enter_isolation_scope

=head1 DESCRIPTION

Internal. See L<Sentry::SDK/"enter_isolation_scope">.

=cut
