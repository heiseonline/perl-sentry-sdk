package Sentry::Transport::Request;
use Sentry::Base -base;

use Sentry::Util qw(reject_unknown_attributes);

# An envelope ready to be posted, for the HTTP client sending it
has url     => sub { die 'url is required' };
has headers => sub { {} };
has body    => sub { die 'body is required' };

# Sentry::Envelope; what is lost if the request fails
has envelope => sub { die 'envelope is required' };

# For log messages, e.g. the event id
has description => '';

# Called with a Sentry::Transport::Response and the request
has on_response => sub { die 'on_response is required' };

# Whether the request is sent in the background, i.e. the application does
# not wait for it
has background => 0;

# Epoch time the request must be done by, if earlier than the sender's
# timeout allows (flush)
has deadline => undef;

sub new ($class, @args) {
  return reject_unknown_attributes($class->SUPER::new(@args));
}

# For the senders
sub respond ($self, $response) {
  $self->on_response->($response, $self);
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::Request - Internal: an envelope ready to be posted

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. URL,
headers and body of an envelope for the senders of
L<Sentry::Transport::Http>, and the callback that gets the
L<Sentry::Transport::Response>.

=cut
