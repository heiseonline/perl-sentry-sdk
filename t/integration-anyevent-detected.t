use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# The tests of integration-anyevent.t with the pure-Perl loop picked before
# the integration is set up: AnyEvent->signal and others are then inherited
# from AnyEvent::Base, some of which replace themselves on their first call
BEGIN {
  eval {
    require AnyEvent;
    1;
  } or plan skip_all => 'AnyEvent not installed';
  $ENV{PERL_ANYEVENT_MODEL} = 'Perl';
  AnyEvent::detect();
}

do "$FindBin::RealBin/integration-anyevent.t" or die $@ || $!;
