use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Sentry::Internal::Base;

use File::Find         ();
use Local::Capture     qw(capture);
use Local::PinnedTools qw(require_pinned);
use Test::More;

require_pinned(qw(App::perlimports PPI));
require App::perlimports::CLI;

# The files below the directories whose name matches $pattern, sorted
sub files_below ($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs);
  return sort @files;
}

# In-process: the perlimports script need not be in PATH
for my $file (files_below(qr/\.pm\z/, 'lib')) {
  local @ARGV = ('--lint', '--config-file', 'perlimports.toml', "$file");
  my ($stdout, $stderr, $exit_code)
    = capture { App::perlimports::CLI->new->run };
  ok !$exit_code, "$file" or diag($stdout . $stderr);
}

done_testing;
