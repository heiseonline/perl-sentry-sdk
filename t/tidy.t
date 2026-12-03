use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use File::Find ();
use Test::More;

# Releases miss the configuration, and other tool versions judge differently
plan skip_all => 'style is checked in a git checkout only' unless -e '.git';
plan skip_all => 'Test::PerlTidy required for this test'
  unless eval { require Test::PerlTidy; 1 };

# The files below the directories whose name matches $pattern, sorted
sub files_below ($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs);
  return sort @files;
}

ok Test::PerlTidy::is_file_tidy($_, '.perltidyrc'), $_
  for files_below(qr/\.(?:pm|pl|t|PL)\z/, qw(lib t examples));

done_testing;
