use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use File::Find ();
use Test::More;

# Releases miss the configuration, and other tool versions judge differently
plan skip_all => 'style is checked in a git checkout only' unless -e '.git';
plan skip_all => 'App::perlimports and Capture::Tiny required for this test'
  unless eval { require App::perlimports::CLI; require Capture::Tiny; 1 };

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
  my ($output, $exit_code)
    = Capture::Tiny::capture_merged(sub { App::perlimports::CLI->new->run });
  ok !$exit_code, "$file" or diag $output;
}

done_testing;
