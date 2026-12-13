package Sentry::Internal::CallContext::Epoch;
use Sentry::Internal::Base;

# Counts the changes that may change the client in effect: init,
# set_client, a replaced global scope. A context resolved before one of
# them is resolved again (e.g. by a request, see Sentry::Instrumentation::Web::Request); one
# integer to compare instead of the scopes to walk. A leaf: Sentry::Scope
# advances it.
my $Epoch = 0;

sub current() {
  $Epoch;
}

sub advance() {
  $Epoch++;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::CallContext::Epoch - Internal: counts the changes of the client in effect

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. See
C<Sentry::Internal::CallContext>.

=cut
