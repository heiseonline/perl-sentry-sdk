package Local::Scopes;
use Sentry::Internal::Base;

use Exporter 'import';
use Sentry::Scope ();

our @EXPORT_OK = qw(fresh_scopes);

# Fresh scopes, as at the start of a program, bound to the client given
# (none without), for tests that build their own clients. Tests through
# the SDK's API have Sentry::Test's reset instead. The one place of the
# tests that knows how scopes are reset: Sentry::Scope->_reset is
# internal.
sub fresh_scopes ($client = undef) {
  Sentry::Scope->_reset;    ## no critic (Subroutines::ProtectPrivateSubs)
  Sentry::Scope->get_global_scope->set_client($client) if $client;
  return $client;
}

1;
