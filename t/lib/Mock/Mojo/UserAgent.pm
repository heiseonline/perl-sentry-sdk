package Mock::Mojo::UserAgent;
use Mojo::Base -base, -signatures;

use Mock::Mojo::Request;
use Mock::Mojo::Response;
use Mock::Mojo::Transaction;
use Mojo::JSON 'decode_json';

has requests => sub { [] };

has next_response => sub { Mock::Mojo::Response->new };

# Holds back the responses of non-blocking requests until respond() is called
has defer     => 0;
has _deferred => sub { [] };

sub post ($self, $url, $headers, $body, $cb = undef) {
  my $envelope = parse_envelope($body);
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
    res => $self->next_response,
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

sub parse_envelope ($body) {
  my ($header, $rest) = split /\n/, $body, 2;
  my @items;
  while (defined $rest && length $rest) {
    (my $item_header, $rest) = split /\n/, $rest, 2;
    my $item    = decode_json($item_header);
    my $payload = substr $rest, 0, $item->{length};
    $rest = substr $rest, $item->{length};
    $rest =~ s/^\n//;
    push @items, { header => $item, payload => decode_json($payload) };
  }

  return { header => decode_json($header), items => \@items };
}

1;
