package Sentry::Instrumentation::HttpClient::FailedRequests;
use Sentry::Internal::Base -base;

use Hash::Util::FieldHash          qw(fieldhash);
use Sentry::Internal::HttpStatus   qw(FIRST_SERVER_ERROR TOO_MANY_REQUESTS);
use Sentry::Internal::StatusCodes  ();
use Sentry::Internal::DataCategory ();
use Sentry::Internal::Tracing::PropagationTargets ();
use Sentry::Internal::Transport::ClientReports    qw(EVENT_PROCESSOR);
use Sentry::Scope                                 ();

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors:
# which responses the HTTP client integrations capture as errors, by the
# options capture_failed_requests, failed_request_status_codes (codes and
# [min, max] ranges) and failed_request_targets (matched like
# trace_propagation_targets)
has enabled => (default => !!0);
has status_codes =>
  (is => 'lazy', default => sub { Sentry::Internal::StatusCodes->new });
has targets => (
  is      => 'lazy',
  default => sub { Sentry::Internal::Tracing::PropagationTargets->new }
);

# Asked for per response: one per client's options, which never change
fieldhash my %Of_options;

sub of_options ($class, $options) {
  return $Of_options{$options} //= $class->new(
    enabled      => !!$options->capture_failed_requests,
    status_codes =>
      Sentry::Internal::StatusCodes->of($options->failed_request_status_codes),
    targets => Sentry::Internal::Tracing::PropagationTargets->new(
      targets => $options->failed_request_targets
    ),
  );
}

# Server errors and throttling are the backend's, the same on each of its
# endpoints and for each operation
sub is_backend_failure ($class, $status) {
  return $status >= FIRST_SERVER_ERROR || $status == TOO_MANY_REQUESTS;
}

sub captures_status ($self, $status) {
  return $self->enabled && $self->status_codes->contains($status);
}

sub captures_url ($self, $url) {
  return $self->enabled && $self->targets->matches($url);
}

sub captures ($self, $status, $url) {
  return $self->captures_status($status) && $self->targets->matches($url);
}

# By unit of work: the failures captured in it. Gone with it. Their
# fingerprints have ids as "*": bounded by the endpoints called.
fieldhash my %Captured;

# A failing backend fails each retry and each call of a unit of work: one
# event per unit of work and failure, the others are breadcrumbs of its
# later events. Dropped ones count like those of a dedupe event processor.
# Outside of units of work (a script, a daemon) that would be once for
# good: each is captured.
sub capture_once ($class, $context, $failure, $capture) {
  my $core = $context->core;
  return if !$core->is_active;
  my $isolation = Sentry::Scope->get_isolation_scope;
  my $unit      = $isolation->unit_of_work;
  return $capture->() if !$unit->is_started;
  my $key = join "\0", $failure->@*;
  if (($Captured{$unit} //= {})->{$key}++) {
    $core->record_lost_event(EVENT_PROCESSOR,
      Sentry::Internal::DataCategory::ERROR);
    return;
  }
  return $capture->();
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

=head2 is_backend_failure

  Sentry::Instrumentation::HttpClient::FailedRequests
    ->is_backend_failure($status);

For integrations of the SDK; may change. Whether a response with this
status is a failure of the backend (5xx, 429) rather than of the request:
such failures group by server and status (see
L<Sentry::SDK/"capture_failed_requests">).

=head2 capture_once

  Sentry::Instrumentation::HttpClient::FailedRequests->capture_once(
    $context, $failure, sub { ...capture the event... });

For integrations of the SDK; may change. Calls the code unless the failure
(a list of strings naming it, e.g. the fingerprint of its event) was
captured in the unit of work in effect before (see
L<Sentry::SDK/"capture_failed_requests">). Such repeats count as dropped by
an event processor in the client reports. Outside of units of work, it
always calls it; if the client of the call (of the
C<Sentry::Internal::CallContext> C<$context>) is not active, never.

=cut
