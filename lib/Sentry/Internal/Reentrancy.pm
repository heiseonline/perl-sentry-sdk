package Sentry::Internal::Reentrancy;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(enter);

# For code the SDK must not run again while it runs, e.g. recording a
# statement whose recording runs statements: a guard holding $$flag true
# until it goes, undef if the flag is true already. Unlike `local`, the
# guard can outlive the block, e.g. in the state of a call's phases.
sub enter($flag) {
  return undef if $$flag;
  $$flag = true;
  return bless \$flag, __PACKAGE__;
}

# Without signature: once per guarded call
sub DESTROY { ## no critic (Subroutines::RequireArgUnpacking)
  ${${$_[0]}} = false;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Reentrancy - Internal: guards against running code again while it runs

=head1 SYNOPSIS

  use Sentry::Internal::Reentrancy qw(enter);

  our $Recording = false;

  sub record(@args) {
    my $recording = enter(\$Recording) // return;
    ...;    # what this calls does not record again
  }

=head1 DESCRIPTION

Internal.

=head2 enter

  my $guard = enter(\$flag) // return;

Sets the flag to true and returns a guard that sets it to false again when
it goes, also when the code dies. Returns undef if the flag is true
already: the code runs inside itself.

=cut
