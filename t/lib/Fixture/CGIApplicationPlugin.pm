package Fixture::CGIApplicationPlugin;
use Sentry::Internal::Base;

# Fixture of t/cgi-application-plugin-sentry.t: the test asserts its lines
# literally; change both together. What its applications run that fails.

# A run mode
sub dies ($app) {
  die "oops\n";
}

# What prerun methods call
sub fails_in_prerun ($app, $rm) {
  die "prerun failed\n";
}

sub fails_in_prerun_with_object ($app, $rm) {
  die Fixture::CGIApplicationPlugin::PrerunError->new;
}

# A callback of a hook of its own
sub fails_with_object ($app) {
  die Fixture::CGIApplicationPlugin::PrerunError->new;
}

# Stringified "...::PrerunError=HASH(...)", which names nothing to group by
package Fixture::CGIApplicationPlugin::PrerunError;
use Sentry::Internal::Base;

sub new     ($class) { bless {}, $class }
sub message ($self)  {'prerun object failed'}

1;
