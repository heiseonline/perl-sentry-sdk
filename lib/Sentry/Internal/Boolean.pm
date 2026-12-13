package Sentry::Internal::Boolean;
use strict;
use warnings;

use Exporter qw(import);

our @EXPORT_OK = qw(false true);

# Perl's booleans, which builtin names from 5.36 on only. Constant subs:
# inlined like `!!1`, and named here, so that clean_namespace knows them
# as imports (constants of `use constant` would take the importer's name).
sub true() {
  !!1;
}
sub false() {
  !!0;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Boolean - Internal: perl's booleans as true and false

=head1 SYNOPSIS

  use Sentry::Internal::Base;    # imports true and false

  # Modules without Sentry::Internal::Base
  use Sentry::Internal::Boolean qw(false true);

=head1 DESCRIPTION

Internal. The constants C<true> and C<false>: perl's booleans (C<!!1> and
C<!!0>), which L<builtin> names from perl 5.36 on only.

=cut
