package My::Cleanup;

# A cleanup handler of a location, as applications configure them
use strict;
use warnings;

use Apache2::Const -compile => qw(OK);
use Apache2::RequestRec  ();
use Apache2::RequestUtil ();

sub cleanup {
  my ($r) = @_;
  open my $log, '>>', $r->dir_config('CleanupLog') or die $!;
  print {$log} $r->uri, "\n";
  close $log;
  return Apache2::Const::OK;
}

1;
