use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# Before anything of the SDK is loaded: what the version module loads
my %before = %INC;
require Sentry::SDK::Version;
my @loaded = sort grep { !exists $before{$_} } keys %INC;

require Sentry::SDK;

describe 'Sentry::SDK::Version' => sub {
  it 'loads nothing but itself' => sub {
    is_deeply \@loaded, ['Sentry/SDK/Version.pm'];
  };

  # The release bumps both
  it 'is the version of Sentry::SDK' => sub {
    is "$Sentry::SDK::VERSION", $Sentry::SDK::Version::VERSION;
  };
};

runtests;
