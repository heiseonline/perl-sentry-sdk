use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Test::More;

# Every test runs without the developer's SENTRY_* and proxy variables and
# without network (see Local::Hermetic)
for my $test (sort glob "$FindBin::RealBin/*.t") {
  open my $fh, '<', $test or die "$test: $!";
  my $code = do {
    local $/;
    <$fh>;
  };
  ok $code =~ /^use Local::(?:Spec|Hermetic);/m, $test =~ s{.*/}{}r;
}

done_testing;
