package Sentry::Tracing::Status;
use Mojo::Base -base, -signatures;

use Hash::Util   qw(lock_hashref_recurse);
use HTTP::Status qw(
  HTTP_BAD_REQUEST
  HTTP_CONFLICT
  HTTP_FORBIDDEN
  HTTP_GATEWAY_TIMEOUT
  HTTP_INTERNAL_SERVER_ERROR
  HTTP_NOT_FOUND
  HTTP_NOT_IMPLEMENTED
  HTTP_PRECONDITION_FAILED
  HTTP_SERVICE_UNAVAILABLE
  HTTP_TOO_MANY_REQUESTS
  HTTP_UNAUTHORIZED
);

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
  HTTP_UNAUTHORIZED()           => Unauthenticated(),
  HTTP_FORBIDDEN()              => PermissionDenied(),
  HTTP_NOT_FOUND()              => NotFound(),
  HTTP_CONFLICT()               => AlreadyExists(),
  HTTP_PRECONDITION_FAILED()    => FailedPrecondition(),
  HTTP_TOO_MANY_REQUESTS()      => ResourceExhausted(),
  _HTTP_CLIENT_CLOSED_REQUEST() => Cancelled(),
  HTTP_NOT_IMPLEMENTED()        => Unimplemented(),
  HTTP_SERVICE_UNAVAILABLE()    => Unavailable(),
  HTTP_GATEWAY_TIMEOUT()        => DeadlineExceeded(),
});

sub from_http_code ($package, $code) {
  return Ok()                          if $code < HTTP_BAD_REQUEST;
  return _STATUS_OF_HTTP_CODE->{$code} if exists _STATUS_OF_HTTP_CODE->{$code};
  return $code < HTTP_INTERNAL_SERVER_ERROR
    ? InvalidArgument()
    : InternalError();
}

1;
