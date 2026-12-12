package Fixture::Subprocess;
use Sentry::Internal::Base;

# Fixture of t/integration-subprocess.t: the test asserts its lines literally; change both
# together.

use IPC::Open3 ();

# Application code running a program that is not there
sub open3_missing () {
  return IPC::Open3::open3(my $in, my $out, undef, '/nonexistent/program');
}

1;
