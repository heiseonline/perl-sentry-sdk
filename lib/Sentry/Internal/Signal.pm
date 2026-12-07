package Sentry::Internal::Signal;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(signal_handler);

# The code a %SIG handler names, as perl calls it: a code ref or the name
# of a subroutine (which perl qualified when it was assigned). Undef for
# none, DEFAULT, IGNORE and undefined subroutines, which perl skips.
sub signal_handler ($handler) {
  return undef    if !$handler || $handler eq 'DEFAULT' || $handler eq 'IGNORE';
  return $handler if ref $handler;

  ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no strict 'refs';
  return defined &{$handler} ? \&{$handler} : undef;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Signal - Internal: the code of a signal handler

=head1 SYNOPSIS

  my $previous = signal_handler($SIG{__DIE__});
  $previous->(@_) if $previous;

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head1 FUNCTIONS

=head2 signal_handler

The code a value of C<%SIG> makes perl call: the code ref, or the
subroutine it names; C<undef> for none, C<DEFAULT>, C<IGNORE> and the
name of an undefined subroutine.

=cut
