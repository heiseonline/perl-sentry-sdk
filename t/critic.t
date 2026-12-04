use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Test::More;

# Releases miss the configuration, and other tool versions judge differently
plan skip_all => 'style is checked in a git checkout only' unless -e '.git';
plan skip_all => 'Test::Perl::Critic required for this test'
  unless eval { require Test::Perl::Critic; 1 };

Test::Perl::Critic->import(-profile => '.perlcriticrc');
all_critic_ok('lib');
