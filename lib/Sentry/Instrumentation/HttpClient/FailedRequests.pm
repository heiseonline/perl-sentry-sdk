package Sentry::Instrumentation::HttpClient::FailedRequests;
use Sentry::Internal::Base -base;

use Hash::Util::FieldHash                         qw(fieldhash);
use List::Util                                    qw(any);
use Sentry::Internal::Tracing::PropagationTargets ();

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors:
# which responses the HTTP client integrations capture as errors, by the
# options capture_failed_requests, failed_request_status_codes (codes and
# [min, max] ranges) and failed_request_targets (matched like
# trace_propagation_targets)
has enabled      => !!0;
has status_codes => sub { [] };
has targets      => sub { Sentry::Internal::Tracing::PropagationTargets->new };

# Asked for per response: one per client's options, which never change
fieldhash my %Of_options;

sub of_options ($class, $options) {
  return $Of_options{$options} //= $class->new(
    enabled      => !!$options->capture_failed_requests,
    status_codes => $options->failed_request_status_codes,
    targets      => Sentry::Internal::Tracing::PropagationTargets->new(
      targets => $options->failed_request_targets
    ),
  );
}

sub captures_status ($self, $status) {
  return $self->enabled
    && any { ref $_ ? $status >= $_->[0] && $status <= $_->[1] : $status == $_ }
    $self->status_codes->@*;
}

sub captures_url ($self, $url) {
  return $self->enabled && $self->targets->matches($url);
}

sub captures ($self, $status, $url) {
  return $self->captures_status($status) && $self->targets->matches($url);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::HttpClient::FailedRequests - Internal: which failed requests become errors

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. See
L<Sentry::SDK/"capture_failed_requests">.

=head1 METHODS

=head2 of_options

  my $failed = Sentry::Instrumentation::HttpClient::FailedRequests
    ->of_options($client->get_options);

The one of the options of a client.

=head2 captures_status

Whether a response with this status is captured, wherever it came from.

=head2 captures_url

Whether a failed request to this URL is captured, whatever its status
(e.g. one whose GraphQL response has errors).

=head2 captures

  $failed->captures($status, $url);

Whether the response with this status to a request to C<$url> is
captured.

=cut
