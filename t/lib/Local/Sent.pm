package Local::Sent;
use Sentry::Base;

use Exporter 'import';

our @EXPORT_OK = qw(payloads_sent);

# Errors, messages and transactions of a Sentry::Transport::Memory, in the
# order they were sent: for tests about how they relate (an error before
# the transaction of its request), which its events and transactions don't
# tell
sub payloads_sent ($transport) {
  return [map { $_->payload }
    grep { $_->type eq 'event' || $_->type eq 'transaction' }
    map { $_->items->@* } $transport->envelopes->@*];
}

1;
