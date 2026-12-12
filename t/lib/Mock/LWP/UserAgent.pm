package Mock::LWP::UserAgent;
use Sentry::Internal::Base 'LWP::UserAgent';

use HTTP::Response;
use Local::HttpStatus qw(HTTP_OK);

has next_status_code => (is => 'rw',   default => HTTP_OK);
has requests         => (is => 'lazy', default => sub { [] });
has responses        => (is => 'rw',   default => sub { [] });
has die_with         => (is => 'rw');

# Those of LWP::UserAgent this mock sets
sub arguments ($class) {
  return (
    Sentry::Internal::Base::attributes($class),
    qw(max_redirect requests_redirectable)
  );
}

sub new ($class, @args) {
  return Sentry::Internal::Base::new(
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
