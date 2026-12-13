use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Local::Conformance qw(conforms);
use Test::More;

# The envelopes of t/envelope-golden.t, as the SDK sends them
for my $file (
  sort glob "$FindBin::RealBin/../../t/golden/envelopes/*.envelope",
) {
  open my $in, '<:raw', $file or die "$file: $!\n";
  conforms(
    do {
      local $/;
      <$in>;
    },
    $file =~ s{.*/}{}r,
  );
}

done_testing;
