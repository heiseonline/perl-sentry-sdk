package Local::Git;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(environment_without_git);

# The environment for the git commands of tests: without GIT_DIR,
# GIT_WORK_TREE, GIT_INDEX_FILE and the like, which would send them to
# the repository the test runs in (e.g. under `git rebase --exec prove`)
# instead of the one the test made.
#
#   local %ENV = environment_without_git();
sub environment_without_git () {
  return map { /\AGIT_/ ? () : ($_ => $ENV{$_}) } keys %ENV;
}

1;
