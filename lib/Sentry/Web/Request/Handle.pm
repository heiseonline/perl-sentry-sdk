package Sentry::Web::Request::Handle;
use Sentry::Base -base;

Sentry::Base::hide_from_carp(__PACKAGE__);

has request  => undef;    # Sentry::Web::Request
has owner    => 0;        # began the request, rather than adopted it
has finished => 0;
has _hold    => undef;

sub data        ($self) { $self->request->data }
sub transaction ($self) { $self->request->transaction }
sub failed      ($self) { $self->request->failed }

sub set_name ($self, @args) {
  $self->request->set_name(@args);
  return $self;
}

sub drop_transaction ($self) {
  $self->request->drop_transaction;
  return $self;
}

sub fail ($self) {
  $self->request->fail;
  return $self;
}

sub cancel ($self) {
  $self->request->cancel;
  return $self;
}

# Adopting adapters end only the transaction: the owner ends the request
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->finished(1);
  if   ($self->owner) { $self->request->finish($http_status) }
  else                { $self->request->finish_transaction($http_status) }
  return $self;
}

# Sends what was held back during the request. Call it when the response
# is complete.
sub release ($self) {
  return $self->_release;
}

# For a request that died where nothing runs after the response (no cleanup
# phase): the events are sent before the error page, all within the
# transport's http_timeout, or they would stay until the next request
sub release_before_response ($self) {
  return $self->_release(before_response => 1);
}

sub _release ($self, %args) {
  my $hold = $self->_hold or return $self;
  $self->_hold(undef);
  $hold->release(%args);
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Web::Request::Handle - Internal: an adapter's part in a request

=head1 DESCRIPTION

Internal. What L<Sentry::Web::Request/begin> returns to a web adapter. The
adapter that began the request finishes its transaction and holds sending
back until L</release>; an adopting adapter (e.g. L<CGI::Application> under
mod_perl) may rename and fail the request and ends its transaction once its
application has answered, but leaves ending the request and sending to the
outer one.

The hold lives here, not in the scope: dropping the handle of an abandoned
request ends it.

=head1 METHODS

=head2 data

=head2 transaction

=head2 failed

Those of the request.

=head2 set_name

  $handle->set_name('GET /users/:id', 'route');

=head2 drop_transaction

See L<Sentry::Web::Request/drop_transaction>.

=head2 fail

Marks the request as failed: its transaction ends with C<internal_error>,
whatever its HTTP status.

=head2 cancel

Marks the request as cancelled by the client; its transaction ends with
status C<cancelled> unless it failed.

=head2 finish

  $handle->finish($http_status);

The response is complete: the owner ends the request, an adopting adapter
its transaction (see L<Sentry::Web::Request/finish_transaction>).

=head2 release

Sends the events held back during the request.

=head2 release_before_response

Sends them for a request that died while the client still waits for the
error page: within the transport's C<http_timeout> as a whole, the rest
later.

=cut
