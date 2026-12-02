use Mojo::Base -strict, -signatures;

use Mojo::File qw(path);
use Test::More;

# Releases miss the configuration, and other tool versions judge differently
plan skip_all => 'style is checked in a git checkout only' unless -e '.git';
plan skip_all => 'Test::PerlTidy required for this test'
  unless eval { require Test::PerlTidy; 1 };

my @files = map { path($_)->list_tree->grep(qr/\.(?:pm|pl|t|PL)\z/)->each }
  qw(lib t examples);

ok Test::PerlTidy::is_file_tidy("$_", '.perltidyrc'), "$_" for sort @files;

done_testing;
