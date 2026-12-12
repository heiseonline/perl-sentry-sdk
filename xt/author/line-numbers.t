use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find ();
use Test::More;

# A line counted from __LINE__ breaks when lines are added between or the
# file is reformatted, without a bug. Code whose lines a test asserts lives
# in a fixture file, asserted literally; a test about its own frames takes
# __LINE__ in the statement it measures (see .github/CONTRIBUTING.md).

# The files below the directories whose name matches $pattern, sorted
sub files_below ($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs);
  return sort @files;
}

my @counted;
for my $file (files_below(qr/\.(?:pm|pl|t)\z/, qw(t xt))) {
  open my $fh, '<', $file or die "Cannot read $file: $!\n";
  while (my $line = <$fh>) {
    push @counted, "$file:$.: $line"
      if $line =~ /__LINE__\s*[-+]|[-+]\s*__LINE__/;
  }
}

is_deeply \@counted, [], 'no line is counted from __LINE__' or diag @counted;

done_testing;
