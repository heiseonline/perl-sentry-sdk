package Local::Wait;
use Sentry::Internal::Base;

use Exporter   qw(import);
use List::Util qw(min);
use POSIX      ();
use Time::HiRes;

our @EXPORT_OK = qw(wait_until wait_for_exit);

use constant { _FIRST_PAUSE => 0.01, _MAX_PAUSE => 0.1, };

# Waits until $done->() returns true, at most $timeout seconds, and returns
# its last result. Polls often at first and less later: fast on a fast
# machine, patient on a busy one.
sub wait_until ($done, $timeout = 10) {
  my $until = Time::HiRes::time + $timeout;
  my $pause = _FIRST_PAUSE;
  while (1) {
    my $result = $done->();
    my $left   = $until - Time::HiRes::time;
    return $result if $result || $left <= 0;
    Time::HiRes::sleep(min $pause, $left);
    $pause = min $pause * 2, _MAX_PAUSE;
  }
}

# Reaps the child $pid within $timeout seconds; returns whether it ended
sub wait_for_exit ($pid, $timeout) {
  return !!wait_until(sub { waitpid($pid, POSIX::WNOHANG()) != 0 }, $timeout);
}

1;
