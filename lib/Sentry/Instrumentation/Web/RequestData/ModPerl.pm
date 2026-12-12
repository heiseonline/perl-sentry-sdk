package Sentry::Instrumentation::Web::RequestData::ModPerl;
use Sentry::Internal::Base 'Sentry::Instrumentation::Web::RequestData';

# An Apache2::RequestRec. It must not be used once the request has ended:
# its memory belongs to the request's pool, so it is let go (see detach).
has r => (is => 'rw');

sub method ($self) {
  return $self->_r->method;
}

# The path as the client sent it, without query string
sub url ($self) {
  my $r      = $self->_r;
  my ($path) = split /\?/, $r->unparsed_uri // '/', 2;
  return $r->construct_url($path);
}

sub query_string ($self) {
  my $query = $self->_r->args;
  return defined $query && length $query ? $query : undef;
}

sub query_params ($self) {
  return $self->parse_query($self->query_string);
}

sub headers ($self) {
  my %headers;
  $self->_r->headers_in->do(
    sub ($name, $value) {
      my $old = $headers{$name};
      $headers{$name}
        = !defined $old       ? $value
        : ref $old eq 'ARRAY' ? [$old->@*, $value]
        :                       [$old, $value];
      return 1;
    }
  );
  return \%headers;
}

sub cookies ($self) {
  return $self->parse_cookies(scalar $self->_r->headers_in->get('Cookie'));
}

sub env ($self) {
  my $r          = $self->_r;
  my $connection = $r->connection;
  return {
    SERVER_NAME => $r->get_server_name,
    SERVER_PORT => $r->get_server_port,
    REMOTE_ADDR => $connection->can('client_ip')
    ? $connection->client_ip
    : $connection->remote_ip,
  };
}

# CGI reads %ENV, which mod_perl sets for the response phase only: the
# request's root span ends in the cleanup phase
sub outlives_frameworks ($self) { return 1 }

# Called once the request's root span has ended. Events captured afterwards get no
# request data rather than touching freed memory.
sub detach ($self) {
  $self->r(undef);
  return $self;
}

sub _r ($self) {
  return $self->r // die "the request has ended\n";
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::RequestData::ModPerl - Request data of a mod_perl request

=head1 DESCRIPTION

See L<Sentry::Instrumentation::Web::RequestData>. Reads an
L<Apache2::RequestRec>: method, URL, query string, headers and cookies.
It never reads the body, which belongs to the application's handler.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=cut
