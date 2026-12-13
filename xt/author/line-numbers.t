use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find ();
use Test::More;

# Lines a test measures in its own file move when lines are added or the
# file is reformatted. Code whose lines a test asserts lives in fixtures
# under t/lib/Fixture, asserted literally (see .github/CONTRIBUTING.md);
# they need not measure lines either. Spelled apart, as this file is
# checked too.
my $LINE = '__' . 'LINE__';

# The files below the directories whose name matches $pattern, sorted
sub files_below($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs,
  );
  return sort @files;
}

my @measured;
for my $file (files_below(qr/\.(?:pm|pl|t)\z/, qw(t xt))) {
  open my $fh, '<', $file or die "Cannot read $file: $!\n";
  while (my $line = <$fh>) {
    push @measured, "$file:$.: $line" if index($line, $LINE) >= 0;
  }
}

is_deeply \@measured, [], "no test measures lines with $LINE" or diag @measured;

done_testing;
