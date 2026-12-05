package Sentry::Client::Part;
use Sentry::Base -base;

use Scalar::Util qw(weaken);

# The client holds its parts: they hold it weakly, and only the
# constructor sets it
sub client ($self) { $self->{client} }
has 'client';

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  weaken $self->{client};
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::Part - Internal: base of the parts of a client

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Base of
L<Sentry::Client::Buffers>, L<Sentry::Client::Telemetry> and
L<Sentry::Client::ReleaseHealth>, which the L<Sentry::Client> passed as
C<client> to the constructor holds. C<client> returns it, C<undef> once
it is gone.

=cut
