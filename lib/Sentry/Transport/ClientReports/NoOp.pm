package Sentry::Transport::ClientReports::NoOp;
use Sentry::Base 'Sentry::Transport::ClientReports';

# Without client reports (option send_client_reports), discards are not
# even counted
sub record ($self, @) {
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::ClientReports::NoOp - Internal: client reports that record nothing

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
L<Sentry::Transport::ClientReports> of a L<Sentry::Transport::Protocol>
with C<send_client_reports> off: recording does nothing, so there is never
a report to take.

=head1 METHODS

=head2 record

Does nothing.

=cut
