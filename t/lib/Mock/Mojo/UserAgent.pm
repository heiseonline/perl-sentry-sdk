package Mock::Mojo::UserAgent;
use Mojo::Base -base, -signatures;

use Mock::Mojo::Request;
use Mock::Mojo::Response;
use Mock::Mojo::Transaction;
use Mock::Sentry::Delivery;

has requests => sub { [] };

has next_response => sub { Mock::Mojo::Response->new };

# Responses to the next requests, before next_response
has responses => sub { [] };

# Holds back the responses of non-blocking requests until respond() is called
has defer     => 0;
has _deferred => sub { [] };

sub post ($self, $url, $headers, $body, $cb = undef) {
  my $envelope = Mock::Sentry::Delivery::parse_envelope($body);
  push $self->requests->@*,
    {
      url        => $url,
      headers    => $headers,
      envelope   => $envelope,
      body       => $envelope->{items}[0]{payload},
      background => !!$cb,
    };

  my $tx = Mock::Mojo::Transaction->new(
    req => Mock::Mojo::Request->new,
    res => shift($self->responses->@*) // $self->next_response,
  );

  return $tx unless $cb;
  return push $self->_deferred->@*, sub { $cb->($self, $tx) }
    if $self->defer;
  return $cb->($self, $tx);
}

sub respond ($self) {
  my @callbacks = $self->_deferred->@*;
  $self->_deferred([]);
  $_->() for @callbacks;
  return;
}

1;
