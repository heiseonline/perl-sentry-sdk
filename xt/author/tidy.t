use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find         ();
use Local::PinnedTools qw(require_pinned);
use Test::More;

require_pinned(qw(Perl::Tidy Test::PerlTidy));

# The files below the directories whose name matches $pattern, sorted
sub files_below ($pattern, @dirs) {
  my @files;
  File::Find::find(
    { no_chdir => 1, wanted => sub { push @files, $_ if -f && /$pattern/ } },
    @dirs);
  return sort @files;
}

# Fixtures keep their layout: tests assert their lines
ok Test::PerlTidy::is_file_tidy($_, '.perltidyrc'),
  $_
  for grep { !m{\At/lib/Fixture/} }
  files_below(qr/\.(?:pm|pl|t|PL)\z/,
    qw(lib t schema xt/author xt/bench xt/conformance));

done_testing;
