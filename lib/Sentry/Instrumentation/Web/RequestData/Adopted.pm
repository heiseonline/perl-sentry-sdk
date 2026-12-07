package Sentry::Instrumentation::Web::RequestData::Adopted;
use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

# The request data of the server and of the framework that adopted its
# request (see Sentry::Instrumentation::Web::Request/begin)
has server    => undef;
has framework => undef;

sub new ($class, %args) {
  my $self = $class->SUPER::new(%args);
  $self->session_cookie($self->framework->session_cookie
      // $self->server->session_cookie);
  return $self;
}

# The server knows the request as the client sent it, also once the
# framework's view is gone
sub method       ($self) { $self->server->method }
sub url          ($self) { $self->server->url }
sub query_string ($self) { $self->server->query_string }
sub query_params ($self) { $self->server->query_params }
sub headers      ($self) { $self->server->headers }
sub cookies      ($self) { $self->server->cookies }
sub env          ($self) { $self->server->env }

# Servers leave the body to the application
sub body ($self, $scrubber) { $self->framework->body($scrubber) }

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::RequestData::Adopted - Request data of an adopted request

=head1 DESCRIPTION

See L<Sentry::Instrumentation::Web::RequestData>. When a framework adopts the
request of a server whose view outlives the framework's (L<CGI::Application>
under mod_perl, where C<%ENV> is gone before the root span of the request ends), the
server describes the request and the framework the body it parsed. Other
servers leave the request data to the framework.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=cut
