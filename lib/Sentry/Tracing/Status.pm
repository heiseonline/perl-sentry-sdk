package Sentry::Tracing::Status;
use Sentry::Base -base;

use Hash::Util qw(lock_hashref_recurse);

# HTTP status codes; constants of their own spare the dependency on
# HTTP::Status (HTTP-Message)
use constant {
  _HTTP_BAD_REQUEST           => 400,
  _HTTP_UNAUTHORIZED          => 401,
  _HTTP_FORBIDDEN             => 403,
  _HTTP_NOT_FOUND             => 404,
  _HTTP_CONFLICT              => 409,
  _HTTP_PRECONDITION_FAILED   => 412,
  _HTTP_TOO_MANY_REQUESTS     => 429,
  _HTTP_INTERNAL_SERVER_ERROR => 500,
  _HTTP_NOT_IMPLEMENTED       => 501,
  _HTTP_SERVICE_UNAVAILABLE   => 503,
  _HTTP_GATEWAY_TIMEOUT       => 504,
};

# nginx: the client closed the connection before the response was sent
use constant _HTTP_CLIENT_CLOSED_REQUEST => 499;

# The operation completed successfully.
sub Ok {'ok'}

# Deadline expired before operation could complete.
sub DeadlineExceeded {'deadline_exceeded'}

# 401 Unauthorized (actually does mean unauthenticated according to RFC 7235)
sub Unauthenticated {'unauthenticated'}

# 403 Forbidden
sub PermissionDenied {'permission_denied'}

# 404 Not Found. Some requested entity (file or directory) was not found.
sub NotFound {'not_found'}

# 429 Too Many Requests
sub ResourceExhausted {'resource_exhausted'}

# Client specified an invalid argument. 4xx.
sub InvalidArgument {'invalid_argument'}

# 501 Not Implemented
sub Unimplemented {'unimplemented'}

# 503 Service Unavailable
sub Unavailable {'unavailable'}

# Other/generic 5xx.
sub InternalError {'internal_error'}

# Unknown. Any non-standard HTTP status code.
sub UnknownError {'unknown_error'}

# The operation was cancelled (typically by the user).
sub Cancelled {'cancelled'}

# Already exists (409)
sub AlreadyExists {'already_exists'}

# Operation was rejected because the system is not in a state required for the operation's
sub FailedPrecondition {'failed_precondition'}

# The operation was aborted, typically due to a concurrency issue.
sub Aborted {'aborted'}

# Operation was attempted past the valid range.
sub OutOfRange {'out_of_range'}

# Unrecoverable data loss or corruption
sub DataLoss {'data_loss'}

# Codes with a status of their own; others map to their class
use constant _STATUS_OF_HTTP_CODE => lock_hashref_recurse({
  _HTTP_UNAUTHORIZED()          => Unauthenticated(),
  _HTTP_FORBIDDEN()             => PermissionDenied(),
  _HTTP_NOT_FOUND()             => NotFound(),
  _HTTP_CONFLICT()              => AlreadyExists(),
  _HTTP_PRECONDITION_FAILED()   => FailedPrecondition(),
  _HTTP_TOO_MANY_REQUESTS()     => ResourceExhausted(),
  _HTTP_CLIENT_CLOSED_REQUEST() => Cancelled(),
  _HTTP_NOT_IMPLEMENTED()       => Unimplemented(),
  _HTTP_SERVICE_UNAVAILABLE()   => Unavailable(),
  _HTTP_GATEWAY_TIMEOUT()       => DeadlineExceeded(),
});

sub from_http_code ($package, $code) {
  return Ok()                          if $code < _HTTP_BAD_REQUEST;
  return _STATUS_OF_HTTP_CODE->{$code} if exists _STATUS_OF_HTTP_CODE->{$code};
  return $code < _HTTP_INTERNAL_SERVER_ERROR
    ? InvalidArgument()
    : InternalError();
}

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::Status - The status values of spans and transactions

=head1 SYNOPSIS

  $span->status(Sentry::Tracing::Status->DeadlineExceeded);

  my $status = Sentry::Tracing::Status->from_http_code(404);    # 'not_found'

=head1 DESCRIPTION

The values of the C<status> of a L<Sentry::Tracing::Span>, see
L<span status|https://develop.sentry.dev/sdk/data-model/event-payloads/span/>.
Each class method returns its string, so a typo dies (no such method)
instead of sending a status Sentry does not know.

=head1 CONSTANTS

=over

=item Ok

C<ok>: the operation succeeded.

=item Cancelled

C<cancelled>: the operation was cancelled, typically by the caller (HTTP
499).

=item UnknownError

C<unknown_error>.

=item InvalidArgument

C<invalid_argument>: the caller gave an invalid argument (HTTP 4xx).

=item DeadlineExceeded

C<deadline_exceeded>: the operation timed out (HTTP 504).

=item NotFound

C<not_found> (HTTP 404).

=item AlreadyExists

C<already_exists> (HTTP 409).

=item PermissionDenied

C<permission_denied> (HTTP 403).

=item ResourceExhausted

C<resource_exhausted>, e.g. a rate limit (HTTP 429).

=item FailedPrecondition

C<failed_precondition>: the system is not in the state the operation
requires (HTTP 412).

=item Aborted

C<aborted>, typically by a concurrency conflict.

=item OutOfRange

C<out_of_range>.

=item Unimplemented

C<unimplemented> (HTTP 501).

=item InternalError

C<internal_error> (HTTP 5xx).

=item Unavailable

C<unavailable> (HTTP 503).

=item DataLoss

C<data_loss>: unrecoverable data loss or corruption.

=item Unauthenticated

C<unauthenticated> (HTTP 401).

=back

=head1 METHODS

=head2 from_http_code

  my $status = Sentry::Tracing::Status->from_http_code($code);

The status of an HTTP response code: C<ok> below 400, the status listed
above for the codes named there, else C<invalid_argument> for other 4xx and
C<internal_error> from 500 on.
L<Sentry::Tracing::Span/"set_http_status"> uses it.

=head1 SEE ALSO

L<Sentry::Tracing::Span>

=cut
