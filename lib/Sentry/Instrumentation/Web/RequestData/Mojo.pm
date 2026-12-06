package Sentry::Instrumentation::Web::RequestData::Mojo;
use Sentry::Base 'Sentry::Instrumentation::Web::RequestData';

use Mojo::Parameters;

# A Mojo::Message::Request. Holding it is fine: unlike the controller, it
# holds nothing that holds the scope.
has req => undef;

# Of the connection; the request does not know them
has [qw(local_port remote_address)];

sub method ($self) {
  return $self->req->method;
}

sub url ($self) {
  return $self->req->url->to_abs->query(Mojo::Parameters->new);
}

sub query_string ($self) {
  my $url   = $self->req->url;
  my $query = $url->query->to_string;
  return length $query ? $query : undef;
}

sub query_params ($self) {
  return $self->req->url->query->to_hash;
}

sub headers ($self) {
  return $self->req->headers->to_hash;
}

sub cookies ($self) {
  return { map { ($_->name, $_->value) } $self->req->cookies->@* };
}

# What a CGI environment would have, as other integrations send it. The
# process environment is no request's, e.g. under the daemon or PSGI. No
# SERVER_NAME: Mojolicious knows only the Host header, which the client
# sets, while CGI servers take it from their configuration.
sub env ($self) {
  my $port = $self->local_port;    # a string, as in CGI environments
  return {
    SERVER_PORT => $port && "$port",
    REMOTE_ADDR => $self->remote_address,
  };
}

sub body ($self, $scrubber) {
  return $scrubber->body($self->req->body_params->to_hash);
}

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Web::RequestData::Mojo - Internal: request data of a Mojolicious request

=head1 DESCRIPTION

Internal, see L<Sentry::Instrumentation::Web::RequestData>. Reads a
L<Mojo::Message::Request>; the body only as form parameters.

=cut
