package Sentry::Internal::HttpTiny;
use Sentry::Internal::Base;

use Exporter                     qw(import);
use Sentry::Internal::HttpStatus qw(CLIENT_FAILED);

our @EXPORT_OK = qw(is_internal_error);

# How HTTP::Tiny reports a request that failed without response
# (connection, TLS, timeout): the error is the content
use constant _INTERNAL_ERROR_REASON => 'Internal Exception';

sub is_internal_error ($response) {
  return ($response->{status} // 0) == CLIENT_FAILED
    && ($response->{reason} // '') eq _INTERNAL_ERROR_REASON;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::HttpTiny - Internal: what HTTP::Tiny's responses mean

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. For the
integration of L<HTTP::Tiny> and the delivery of the SDK's envelopes with
it, also in the sender process.

=head2 is_internal_error

  my $failed = is_internal_error($response);

Whether the response of L<HTTP::Tiny> stands for a request that failed
without response (status 599, reason C<Internal Exception>); its content
is the error then.

=cut
