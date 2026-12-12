package Fixture::PlackMiddleware;
use Sentry::Internal::Base;

# Fixture of t/plack-middleware-sentry-sdk.t: the test asserts its lines
# literally; change both together.

use Exporter qw(import);

our @EXPORT_OK = qw(inner_failure);

sub inner_failure () { die "inner\n" }

1;
