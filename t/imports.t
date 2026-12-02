use Mojo::Base -strict, -signatures;

use Mojo::File qw(path);
use Test::More;

# Releases miss the configuration, and other tool versions judge differently
plan skip_all => 'style is checked in a git checkout only' unless -e '.git';
plan skip_all => 'App::perlimports and Capture::Tiny required for this test'
  unless eval { require App::perlimports::CLI; require Capture::Tiny; 1 };

# In-process: the perlimports script need not be in PATH
for my $file (path('lib')->list_tree->grep(qr/\.pm\z/)->sort->each) {
  local @ARGV = ('--lint', '--config-file', 'perlimports.toml', "$file");
  my ($output, $exit_code)
    = Capture::Tiny::capture_merged(sub { App::perlimports::CLI->new->run });
  ok !$exit_code, "$file" or diag $output;
}

done_testing;
