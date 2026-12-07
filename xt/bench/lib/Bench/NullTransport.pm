package Bench::NullTransport;
use Sentry::Internal::Base 'Sentry::Transport';

# Serializes like the HTTP transport does in the worker before it hands the
# bytes to its sender process, and drops them: the work in the request
# process without the network. A class name, not an instance, as options:
# the CGI::Application plugin compares the options at every request.
our $Bytes = 0;    ## no critic (Variables::ProhibitPackageVars)

sub send_envelope ($self, $envelope) {
  $Bytes += length $envelope->serialize;
  return;
}

1;
