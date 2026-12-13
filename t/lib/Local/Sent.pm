package Local::Sent;
use Sentry::Internal::Base;

use Exporter 'import';

our @EXPORT_OK = qw(payloads_sent);

# Errors, messages and spans of a Sentry::Transport::Memory, in the order
# they were sent: for tests about how they relate (an error before the span
# of its request), which its events and spans don't tell
sub payloads_sent($transport) {
  return [
    map { $_->type eq 'span' ? $_->payload->{items}->@* : $_->payload }
      grep { $_->type eq 'event' || $_->type eq 'span' }
      map { $_->items->@* }
      $transport->envelopes->@*,
  ];
}

1;
