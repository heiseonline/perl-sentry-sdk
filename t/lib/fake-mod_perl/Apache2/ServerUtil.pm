package Apache2::ServerUtil;
use Sentry::Internal::Base;

use Apache2::ServerRec ();

# The main server (Apache2::ServerRec); tests chain virtual hosts by next
sub server ($class) {
  state $server = Apache2::ServerRec->new;
  return $server;
}

1;
