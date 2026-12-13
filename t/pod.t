use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Test::More;

plan skip_all => 'set TEST_POD to enable this test (developer only!)'
  unless $ENV{TEST_POD} || $ENV{TEST_ALL};
plan skip_all => 'Test::Pod 1.14+ required for this test!'
  unless eval 'use Test::Pod 1.14; 1';

my @files = all_pod_files();
pod_file_ok($_) for @files;

# Every module says what it is instead of leaving users to guess from the
# code
for my $file (grep { /\.pm\z/ } @files) {
  my $source = do {
    local (@ARGV, $/) = $file;
    <>;
  };
  my ($package) = $source =~ /^package\s+([\w:]+)/m;
  my ($name) = $source =~ /^=head1\s+NAME\s*\n\s*\n(\S+ - \S.*)$/m;
  ok defined $name, "$file has a NAME section" or next;
  like $name, qr/\A\Q$package\E - \S/, "$file: NAME section names $package";
}

done_testing;
