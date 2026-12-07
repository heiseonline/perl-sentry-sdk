use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use Local::PinnedTools qw(require_pinned);
use Test::More;

require_pinned(qw(Perl::Critic PPI Test::Perl::Critic));

Test::Perl::Critic->import(-profile => '.perlcriticrc');
all_critic_ok('lib');
