package Sentry::Internal::Integration::NetAmazonS3::Recorder;
use Sentry::Internal::Base -base;

# Between Net::Amazon::S3 and its error handler, which may croak or confess
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

has handler     => undef;
has on_response => undef;

# What Net::Amazon::S3 asks of its error handlers
sub handle_error ($self, $response, @args) {
  $self->on_response->($response);
  return $self->handler->handle_error($response, @args);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::NetAmazonS3::Recorder - Internal: an error handler of Net::Amazon::S3 recording the response

=head1 DESCRIPTION

Internal to L<Sentry::Integration::NetAmazonS3>: passes each response to
C<on_response>, then to the error handler it stands in for, whose result
it returns.

=head1 METHODS

=head2 handle_error

  $recorder->handle_error($response);

=cut
