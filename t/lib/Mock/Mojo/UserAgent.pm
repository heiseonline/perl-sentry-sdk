package Mock::Mojo::UserAgent;
use Mojo::Base -base, -signatures;

use Mock::Mojo::Request;
use Mock::Mojo::Response;
use Mock::Mojo::Transaction;

has requests => sub { [] };

has next_response => sub { Mock::Mojo::Response->new };

sub post ($self, $url, $headers, @payload) {
  my $cb = ref $payload[-1] eq 'CODE' ? pop @payload : undef;
  push $self->requests->@*,
    { url => $url, headers => $headers, body => $payload[-1], };

  my $tx = Mock::Mojo::Transaction->new(
    req => Mock::Mojo::Request->new,
    res => $self->next_response,
  );

  return $cb ? $cb->($self, $tx) : $tx;
}

1;
