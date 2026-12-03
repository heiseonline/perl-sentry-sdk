package Sentry::Web::RequestData::CGI;
use Sentry::Base 'Sentry::Web::RequestData';

use constant _FORM_CONTENT_TYPE =>
  qr{\A(?:application/x-www-form-urlencoded|multipart/form-data)\b}i;
use constant _JSON_CONTENT_TYPE => qr{\Aapplication/(?:[\w.-]+\+)?json\b}i;

# A CGI object, or one of a subclass (CGI::Fast)
has cgi => undef;

sub method ($self) {
  return $self->cgi->request_method;
}

sub url ($self) {
  return $self->cgi->url(-path_info => 1);
}

sub query_params ($self) {
  my $q = $self->cgi;
  return { map { ($_ => _single_or_list([$q->url_param($_)])) }
    grep {defined} $q->url_param };
}

# HTTP_* through the object, whose class may read another environment than
# %ENV; CGI has no accessor for the Content-Length
sub headers ($self) {
  my $q = $self->cgi;
  return $self->cgi_headers({
    (map { ($_ => scalar $q->http($_)) } $q->http),
    CONTENT_TYPE   => scalar $q->content_type,
    CONTENT_LENGTH => $ENV{CONTENT_LENGTH},
  });
}

sub cookies ($self) {
  my $q = $self->cgi;
  return { map { ($_ => $q->cookie($_)) } $q->cookie };
}

sub env ($self) {
  return \%ENV;
}

sub body ($self, $scrubber) {
  my $q      = $self->cgi;
  my $method = uc($q->request_method // 'GET');
  return undef if $method eq 'GET' || $method eq 'HEAD';

  my $content_type = $q->content_type // '';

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

1;

=encoding utf8

=head1 NAME

Sentry::Web::RequestData::CGI - Internal: request data of a CGI object

=head1 DESCRIPTION

Internal, see L<Sentry::Web::RequestData>. Reads a L<CGI> object: form
parameters (C<application/x-www-form-urlencoded>, C<multipart/form-data>
without uploads) and JSON bodies; other bodies are never sent.

=cut
