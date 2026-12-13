use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find ();
use Pod::Checker ();
use Test::More;

# What Test::Pod lets pass: links to sections that do not exist (e.g.
# to one name of a heading naming several)

# The files below the directories whose name matches $pattern, sorted
sub files_below($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs,
  );
  return sort @files;
}

for my $file (files_below(qr/\.(?:pm|pod)\z/, 'lib')) {
  my $report = '';
  open my $out, '>', \$report or die $!;
  my $checker = Pod::Checker->new(-warnings => 0);
  $checker->parse_from_file($file, $out);
  ok $checker->num_errors <= 0, $file or diag $report;
}

done_testing;
