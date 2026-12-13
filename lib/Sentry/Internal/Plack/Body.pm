package Sentry::Internal::Plack::Body;
use Sentry::Internal::Base -base;

use Sentry::Internal::Stacktrace ();

Sentry::Internal::Stacktrace->register_frame_filter(
  __PACKAGE__,
  kind => Sentry::Internal::Stacktrace::SDK_CODE,
);

# A response body that tells when the server is done with it: PSGI servers
# call close on body objects once they have written them
has [qw(body on_close)];
has _index => (is => 'rw', default => 0);
has _closed => (is => 'rw', default => false);

sub getline($self) {
  my $body = $self->body;
  return $body->getline if ref $body ne 'ARRAY';

  my $index = $self->_index;
  return undef if $index >= @$body;
  $self->_index($index + 1);
  return $body->[$index];
}

sub close($self) {
  return if $self->_closed;
  $self->_closed(true);
  $self->body->close if ref $self->body ne 'ARRAY';
  $self->on_close->();
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Plack::Body - Internal: a response body that tells when it was written

=head1 DESCRIPTION

Internal, see L<Plack::Middleware::SentrySDK>. Wraps an array or handle
body; calls C<on_close> when the server closes it.

=head1 METHODS

=head2 getline, close

The PSGI body interface.

=cut
