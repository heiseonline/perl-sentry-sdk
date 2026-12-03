use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Local::HttpStatus qw(HTTP_NOT_FOUND HTTP_OK HTTP_SERVICE_UNAVAILABLE);
use Sentry::Tracing::Status;
use Test::More;

is(Sentry::Tracing::Status->from_http_code(HTTP_OK),        'ok');
is(Sentry::Tracing::Status->from_http_code(HTTP_NOT_FOUND), 'not_found');
is(Sentry::Tracing::Status->from_http_code(HTTP_SERVICE_UNAVAILABLE),
  'unavailable');
is(Sentry::Tracing::Status->from_http_code(499), 'cancelled');

done_testing;
