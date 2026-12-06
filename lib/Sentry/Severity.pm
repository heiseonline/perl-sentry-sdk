package Sentry::Severity;
use Sentry::Internal::Base;

use Exporter qw(import);

use constant {
  FATAL   => 'fatal',
  ERROR   => 'error',
  WARNING => 'warning',
  INFO    => 'info',
  DEBUG   => 'debug',
};

our @EXPORT_OK   = qw(FATAL ERROR WARNING INFO DEBUG);
our %EXPORT_TAGS = (all => \@EXPORT_OK);

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Severity - The levels of events and breadcrumbs

=head1 SYNOPSIS

  use Sentry::Severity qw(WARNING DEBUG);

  Sentry::SDK->set_level(WARNING);

  Sentry::SDK->add_breadcrumb({ message => 'cache miss', level => DEBUG });

  # Or without importing
  use Sentry::Severity ();
  Sentry::SDK->capture_message('Disk almost full', Sentry::Severity::WARNING);

=head1 DESCRIPTION

Constants of the levels Sentry knows, so that a typo dies when perl
compiles the code (under C<use strict>) instead of sending a level Sentry
does not know. Nothing is exported by default; C<:all> exports all.
C<Sentry::Internal::CheckIn> has an C<ERROR> of its own: import at most one of
them.

Mind that C<< => >> quotes a bare word on its left: write
C<< WARNING() => ... >> or C<< Sentry::Severity::WARNING => ... >> for a
level as hash key.

=head1 CONSTANTS

=over

=item FATAL

C<fatal>

=item ERROR

C<error>: the default of exceptions.

=item WARNING

C<warning>

=item INFO

C<info>: the default of messages.

=item DEBUG

C<debug>

=back

=head1 SEE ALSO

L<Sentry::SDK/"set_level">, L<Sentry::SDK/"add_breadcrumb">

=cut
