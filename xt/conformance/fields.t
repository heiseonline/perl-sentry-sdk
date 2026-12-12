use FindBin ();
use lib "$FindBin::RealBin/../author/lib";
use Sentry::Internal::Base;

use Local::PinnedTools qw(require_pinned);
use Test::More;

# Local::PayloadFields is generated from the schemas of schema/,
# tidied with the pinned Perl::Tidy: a change of either without running
# make -C schema shows here
require_pinned(qw(Perl::Tidy));

my $output
  = qx{$^X $FindBin::RealBin/../../schema/generate-perl.pl --check 2>&1};
is_deeply [$? >> 8, $output], [0, ''],
  'Local::PayloadFields is what schema/ generates';

done_testing;
