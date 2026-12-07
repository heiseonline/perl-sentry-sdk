package Local::HttpStatus;
use Sentry::Internal::Base;

use Exporter 'import';

# The status codes the tests use; HTTP::Status would be a test dependency
# for five numbers
use constant {
  HTTP_OK                    => 200,
  HTTP_CREATED               => 201,
  HTTP_NOT_FOUND             => 404,
  HTTP_INTERNAL_SERVER_ERROR => 500,
  HTTP_SERVICE_UNAVAILABLE   => 503,
};

our @EXPORT_OK = qw(HTTP_OK HTTP_CREATED HTTP_NOT_FOUND
  HTTP_INTERNAL_SERVER_ERROR HTTP_SERVICE_UNAVAILABLE);

1;
