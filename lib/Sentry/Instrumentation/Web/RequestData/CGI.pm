package Sentry::Instrumentation::Web::RequestData::CGI;
use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

use Sentry::Internal::Try qw(try_catch);
use Sentry::Scope         ();

use constant _FORM_CONTENT_TYPE =>
  qr{\A(?:application/x-www-form-urlencoded|multipart/form-data)\b}i;
use constant _JSON_CONTENT_TYPE => qr{\Aapplication/(?:[\w.-]+\+)?json\b}i;

# A CGI object, or one of a subclass (CGI::Fast)
has cgi => undef;

# CGI reads the request from %ENV whenever it is asked, and FastCGI loops
# may reset %ENV once a request is served, before its root span is sent:
# what describes the request is read when it begins. Without a client
# nothing is sent after the request, and nothing may ever need it: it is
# read when asked, during the request. CGI has parsed the body into the
# object; collecting and scrubbing it stay on demand.
sub new ($class, %args) {
  my $self = $class->SUPER::new(%args);
  $self->_read if Sentry::Scope->get_client->is_active;
  return $self;
}

# Once: a failure is kept for those asking
sub _read ($self) {
  return $self->{_request} if $self->{_request} || $self->{_read_failed};
  return $self->{_request} = try_catch(
    sub { _read_request($self->cgi) },
    sub ($error) {
      $self->{_read_failed} = !!1;
      $self->{_read_error}  = $error;
      return undef;
    }
  );
}

sub _read_request ($q) {
  return {
    method       => scalar $q->request_method,
    url          => scalar $q->url(-path_info => 1),
    query_string => length($ENV{QUERY_STRING} // '')
    ? $ENV{QUERY_STRING}
    : undef,
    query_params => {
      map  { ($_ => _single_or_list([$q->url_param($_)])) }
      grep {defined} $q->url_param
    },

    # HTTP_* through the object, whose class may read another environment
    # than %ENV; CGI has no accessor for the Content-Length
    headers => {
      (map { ($_ => scalar $q->http($_)) } $q->http),
      CONTENT_TYPE   => scalar $q->content_type,
      CONTENT_LENGTH => $ENV{CONTENT_LENGTH},
    },
    content_type => scalar $q->content_type,
    cookie       => scalar $q->raw_cookie,
    env => { map { ($_ => $ENV{$_}) } grep { !ref $ENV{$_} } keys %ENV },
  };
}

# Collecting the request data fails as reading it did
sub _request ($self) {
  return $self->_read // die $self->{_read_error};
}

# Of every request: integrations name requests by it
sub method ($self) {
  return $self->_request->{method}
    if $self->{_request} || $self->{_read_failed};
  return scalar $self->cgi->request_method;
}

sub url ($self) {
  return $self->_request->{url};
}

sub query_string ($self) {
  return $self->_request->{query_string};
}

sub query_params ($self) {
  return $self->_request->{query_params};
}

sub headers ($self) {
  return $self->cgi_headers($self->_request->{headers});
}

sub cookies ($self) {
  return $self->parse_cookies($self->_request->{cookie});
}

sub env ($self) {
  return $self->_request->{env};
}

sub body ($self, $scrubber) {
  my $method = uc($self->method // 'GET');
  return undef if $method eq 'GET' || $method eq 'HEAD';

  my $q            = $self->cgi;
  my $content_type = $self->_request->{content_type} // '';

  # CGI keeps other bodies as a whole in POSTDATA, PUTDATA or PATCHDATA
  return $scrubber->json_body(scalar $q->param("${method}DATA"))
    if $content_type =~ _JSON_CONTENT_TYPE;

  return undef unless $content_type =~ _FORM_CONTENT_TYPE;

  my %form = map { _form_field($q, $_) } $q->param;
  return $scrubber->body(\%form);
}

# Uploads are file handles; their content is never sent
sub _form_field ($q, $name) {
  my @values = grep { !ref } _multi_param($q, $name);
  return @values ? ($name => _single_or_list(\@values)) : ();
}

# CGI warns about param() in list context since 4.08, multi_param() is newer
sub _multi_param ($q, $name) {
  return $q->can('multi_param') ? $q->multi_param($name) : $q->param($name);
}

sub _single_or_list ($values) {
  return $values->@* == 1 ? $values->[0] : $values;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::RequestData::CGI - Request data of a CGI object

=head1 DESCRIPTION

See L<Sentry::Instrumentation::Web::RequestData>. Reads a L<CGI> object: form
parameters (C<application/x-www-form-urlencoded>, C<multipart/form-data>
without uploads) and JSON bodies; other bodies are never sent.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=cut
