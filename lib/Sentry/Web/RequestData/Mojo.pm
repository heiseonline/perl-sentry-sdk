package Sentry::Web::RequestData::Mojo;
use Sentry::Base 'Sentry::Web::RequestData';

use Mojo::Parameters;

# A Mojo::Message::Request. Holding it is fine: unlike the controller, it
# holds nothing that holds the scope.
has req => undef;

sub method ($self) {
  return $self->req->method;
}

sub url ($self) {
  return $self->req->url->to_abs->query(Mojo::Parameters->new);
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

sub env ($self) {
  return \%ENV;
}

sub body ($self, $scrubber) {
  return $scrubber->body($self->req->body_params->to_hash);
}

1;

=encoding utf8

=head1 NAME

Sentry::Web::RequestData::Mojo - Internal: request data of a Mojolicious request

=head1 DESCRIPTION

Internal, see L<Sentry::Web::RequestData>. Reads a
L<Mojo::Message::Request>; the body only as form parameters.

=cut
