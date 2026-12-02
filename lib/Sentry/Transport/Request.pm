package Sentry::Transport::Request;
use Mojo::Base -base, -signatures;

use Sentry::Util qw(reject_unknown_attributes);

# An envelope ready to be posted, for the HTTP client sending it
has url     => sub { die 'url is required' };
has headers => sub { {} };
has body    => sub { die 'body is required' };

# Sentry::Envelope; what is lost if the request fails
has envelope => sub { die 'envelope is required' };

# For log messages, e.g. the event id
has description => '';

# Called with a Sentry::Transport::Response
has on_response => sub { die 'on_response is required' };

sub new ($class, @args) {
  return reject_unknown_attributes($class->SUPER::new(@args));
}

1;
