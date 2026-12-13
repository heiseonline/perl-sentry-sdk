package Apache2::MPM;
use Sentry::Internal::Base;

our $Threaded = 0;

sub is_threaded($class) {
  return $Threaded;
}

1;
