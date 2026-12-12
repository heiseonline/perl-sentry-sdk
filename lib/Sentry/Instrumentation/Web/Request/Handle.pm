package Sentry::Instrumentation::Web::Request::Handle;
use Sentry::Internal::Base -base;

Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

has 'request';                     # Sentry::Instrumentation::Web::Request
has owner    => (default => 0);    # began the request, rather than adopted it
has finished => (is      => 'rw', default => 0);
has _hold    => (is      => 'rw');

sub data   ($self) { $self->request->data }
sub span   ($self) { $self->request->span }
sub failed ($self) { $self->request->failed }

sub set_name ($self, @args) {
  $self->request->set_name(@args);
  return $self;
}

sub set_route ($self, $route) {
  $self->request->set_route($route);
  return $self;
}

sub set_function_name ($self, $name) {
  $self->request->set_function_name($name);
  return $self;
}

sub drop_span ($self) {
  $self->request->drop_span;
  return $self;
}

sub fail ($self) {
  $self->request->fail;
  return $self;
}

# Adopting adapters end only the span: the owner ends the request
sub finish ($self, $http_status = undef) {
  return $self if $self->finished;
  $self->finished(1);
  if   ($self->owner) { $self->request->finish($http_status) }
  else                { $self->request->finish_span($http_status) }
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

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::Request::Handle - An adapter's part in a request

=head1 DESCRIPTION

What L<Sentry::Instrumentation::Web::Request/begin> returns to a web adapter. The
adapter that began the request ends its span and holds sending back
until L</release>; an adopting adapter (e.g. L<CGI::Application> under
mod_perl) may rename and fail the request and ends its span once its
application has answered, but leaves ending the request and sending to the
outer one.

The hold lives here, not in the scope: dropping the handle of an abandoned
request ends it.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 data

=head2 span

=head2 failed

Those of the request.

=head2 set_name

  $handle->set_name('GET /users/:id', 'route');

=head2 set_route

  $handle->set_route('/users/:id');

See L<Sentry::Instrumentation::Web::Request/set_route>.

=head2 set_function_name

  $handle->set_function_name('My::App::show');

See L<Sentry::Instrumentation::Web::Request/set_function_name>.

=head2 drop_span

See L<Sentry::Instrumentation::Web::Request/drop_span>.

=head2 fail

Marks the request as failed: its span ends with status C<error>, whatever
its HTTP status.

=head2 finish

  $handle->finish($http_status);

The response is complete: the owner ends the request, an adopting adapter
its span (see L<Sentry::Instrumentation::Web::Request/finish_span>).

=head2 release

Sends the events held back during the request.

=head2 release_before_response

Sends them for a request that died while the client still waits for the
error page: within the transport's C<http_timeout> as a whole, the rest
later.

=cut
