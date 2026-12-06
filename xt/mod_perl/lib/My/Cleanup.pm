package My::Cleanup;

# A cleanup handler of a location, as applications configure them; logs
# whether it still runs in the request Sentry traces
use strict;
use warnings;

use Apache2::Const -compile => qw(OK);
use Apache2::RequestRec                   ();
use Apache2::RequestUtil                  ();
use Sentry::Instrumentation::Web::Request ();

sub cleanup {
  my ($r) = @_;
  open my $log, '>>', $r->dir_config('CleanupLog') or die $!;
  print {$log} $r->uri, ' ',
    (Sentry::Instrumentation::Web::Request->current ? 'traced' : 'untraced'),
    "\n";
  close $log;
  return Apache2::Const::OK;
}

1;
