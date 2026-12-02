package Mock::LWP::UserAgent;
use Mojo::Base 'LWP::UserAgent', -signatures;

use HTTP::Response;
use HTTP::Status ':constants';

has next_status_code => HTTP_OK;
has requests         => sub { [] };
has responses        => sub { [] };
has die_with         => undef;

sub new ($class, @args) {
  return Mojo::Base::new(
    $class,
    max_redirect          => 7,
    requests_redirectable => ['GET', 'HEAD'],
    @args
  );
}

# The network layer below simple_request
sub send_request ($self, $request, @args) {
  push $self->requests->@*, $request;
  die $self->die_with if $self->die_with;

  my $response = shift($self->responses->@*)
    // HTTP::Response->new($self->next_status_code);
  $response->request($request);
  return $response;
}

1;
