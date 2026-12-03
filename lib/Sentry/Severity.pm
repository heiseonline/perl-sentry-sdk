package Sentry::Severity;
use Sentry::Base -base;

sub Fatal   {'fatal'}
sub Error   {'error'}
sub Warning {'warning'}
sub Info    {'info'}
sub Debug   {'debug'}

1;

=encoding utf8

=head1 NAME

Sentry::Severity - The levels of events and breadcrumbs

=head1 SYNOPSIS

  Sentry::SDK->set_level(Sentry::Severity->Warning);

  Sentry::SDK->add_breadcrumb({
    message => 'cache miss',
    level   => Sentry::Severity->Debug,
  });

=head1 DESCRIPTION

Each class method returns the string Sentry expects, so a typo dies (no
such method) instead of sending a level Sentry does not know.

=head1 CONSTANTS

=over

=item Fatal

C<fatal>

=item Error

C<error>: the default of exceptions.

=item Warning

C<warning>

=item Info

C<info>: the default of messages.

=item Debug

C<debug>

=back

=head1 SEE ALSO

L<Sentry::SDK/"set_level">, L<Sentry::SDK/"add_breadcrumb">

=cut
