package Fixture::Log4perlApp;
use Sentry::Internal::Base;

# Fixture of t/integration-log4perl.t: the test asserts its lines
# literally; change both together. An application writing with confess.

use Log::Log4perl ();

# Confessing in a lexical sub, which has no package in its name
sub calls_confessing () {
  my sub confessing () {
    Log::Log4perl->get_logger('My::App')->logconfess('gone');
  }
  confessing();
}

1;
