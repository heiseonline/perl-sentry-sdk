use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Sentry::Severity;
use Test::More;

is(Sentry::Severity->Fatal   => 'fatal');
is(Sentry::Severity->Error   => 'error');
is(Sentry::Severity->Warning => 'warning');
is(Sentry::Severity->Info    => 'info');
is(Sentry::Severity->Debug   => 'debug');

done_testing;
