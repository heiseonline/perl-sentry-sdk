use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find ();
use Sentry::Integration::Base ();
use Test::More;

# The SDK's integrations implement install, which setup_once calls once
# per process: one way to set up, whatever an integration patches with
my @integrations;
File::Find::find(
  {
    no_chdir => 1,
    wanted => sub {
      push @integrations, s{\Alib/}{}r =~ s{\.pm\z}{}r =~ s{/}{::}gr
        if m{\Alib/Sentry/(?:Internal/)?Integration/[^/]+\.pm\z};
    },
  },
  qw(lib/Sentry/Integration lib/Sentry/Internal/Integration),
);

my @overriding = grep {
  require (s{::}{/}gr . '.pm');
  $_->isa('Sentry::Integration::Base') &&
    $_->can('setup_once') != \&Sentry::Integration::Base::setup_once;
} sort @integrations;

ok scalar @integrations, 'finds the integrations';
is_deeply \@overriding, [], 'no integration of the SDK overrides setup_once';

done_testing;
