package Sentry::Instrumentation::Web::RequestData::Env;
use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

# A CGI environment: of a FastCGI request, or of PSGI, whose environment
# extends the CGI one
has environment => (is => 'lazy', default => sub { {} });

# Copies the plain values: FastCGI replaces its environment per request, and
# a PSGI environment refers to what refers to the request (e.g. its cleanup
# handlers), which would never be freed
sub new ($class, %args) {
  my $env = $args{environment} // {};
  return $class->SUPER::new(%args,
    environment =>
      { map { ($_ => $env->{$_}) } grep { !ref $env->{$_} } keys $env->%* });
}

sub method ($self) {
  return $self->environment->{REQUEST_METHOD};
}

sub url ($self) {
  my $env    = $self->environment;
  my $https  = lc($env->{HTTPS} // '');
  my $scheme = $env->{'psgi.url_scheme'}
    // ($https eq 'on' || $https eq '1' ? 'https' : 'http');
  my $host = $env->{HTTP_HOST} // join ':', grep {defined} $env->{SERVER_NAME},
    $env->{SERVER_PORT};
  return "$scheme://$host" . $self->path;
}

# The path the client asked for, without query string
sub path ($self) {
  my $env    = $self->environment;
  my ($path) = split /\?/, $env->{REQUEST_URI} // '', 2;
  return $path if defined $path && length $path;
  return ($env->{SCRIPT_NAME} // '') . ($env->{PATH_INFO} // '') || '/';
}

sub query_string ($self) {
  my $query = $self->environment->{QUERY_STRING};
  return defined $query && length $query ? $query : undef;
}

sub query_params ($self) {
  return $self->parse_query($self->query_string);
}

sub headers ($self) {
  return $self->cgi_headers($self->environment);
}

sub cookies ($self) {
  return $self->parse_cookies($self->environment->{HTTP_COOKIE});
}

sub env ($self) {
  return $self->environment;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::RequestData::Env - Request data of a CGI environment

=head1 DESCRIPTION

See L<Sentry::Instrumentation::Web::RequestData>. Reads a CGI
environment (FastCGI, PSGI): method, URL, query string, headers and
cookies. It never reads the body, which belongs to the application.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 METHODS

=head2 path

The path the client asked for, without query string.

=cut
