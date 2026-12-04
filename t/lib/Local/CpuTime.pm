package Local::CpuTime;
use Sentry::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(cpu_seconds);

# CPU seconds rather than wall time, so that a parallel test run doesn't
# make time budgets flaky
sub cpu_seconds ($code) {
  my ($user, $system) = times;
  $code->();
  my ($user_after, $system_after) = times;
  return $user_after - $user + $system_after - $system;
}

1;
