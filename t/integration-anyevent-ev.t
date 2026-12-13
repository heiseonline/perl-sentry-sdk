use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

# The tests of integration-anyevent.t with the EV backend, which AnyEvent
# picks before the integration is set up (with the pure-Perl loop, after)
BEGIN {
  eval {
    require EV;
    1;
  } or plan skip_all => 'EV not installed';
  $ENV{PERL_ANYEVENT_MODEL} = 'EV';
  require AnyEvent;
  AnyEvent::detect();
}

do "$FindBin::RealBin/integration-anyevent.t" or die $@ || $!;
