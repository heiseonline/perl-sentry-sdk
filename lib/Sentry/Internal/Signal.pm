package Sentry::Internal::Signal;
use Sentry::Internal::Base;

use B ();
use Exporter qw(import);
use Sentry::Internal::Try qw(try_catch);

our @EXPORT_OK = qw(is_skipped_running signal_handler);

# The code a %SIG handler names, as perl calls it: a code ref or the name
# of a subroutine (which perl qualified when it was assigned). Undef for
# none, DEFAULT, IGNORE and undefined subroutines, which perl skips.
sub signal_handler($handler) {
  return undef if !$handler || $handler eq 'DEFAULT' || $handler eq 'IGNORE';
  return $handler if ref $handler;

  ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no strict 'refs';
  return defined &{$handler} ? \&{$handler} : undef;
}

# Whether perl skips $code as a handler because it is running. Before
# 5.42 it calls no handler that runs already, e.g. CGI::Carp's die called
# directly and dying; from 5.42 on it calls none while it runs one as a
# handler, but calls such a die once more. Asked of perl, not its version.
use constant _SKIPS_RUNNING => do {
  my $calls = 0;
  my $probe;
  $probe = sub (@) { CORE::die "probe\n" if !$calls++ };
  local $SIG{__DIE__} = $probe;
  try_catch(
    sub {
      $probe->();
      true;
    },
    sub ($) { false },
  ) and die "The probe of die handlers did not die\n";
  undef $probe;
  $calls == 1;
};

sub is_skipped_running($code) {
  return _SKIPS_RUNNING && !!B::svref_2object($code)->DEPTH;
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

=head2 is_skipped_running

Whether perl would not call the code as a C<__DIE__> or C<__WARN__>
handler now because it is running: before perl 5.42 it skips such a
handler; from 5.42 on it calls no handler while one runs as a handler,
but calls one that runs otherwise (e.g. called directly).

=cut
