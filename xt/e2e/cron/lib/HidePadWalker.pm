# Loaded with -M: as on a host where PadWalker is not installed
package HidePadWalker;
use strict;
use warnings;

unshift @INC, sub {
  my (undef, $file) = @_;
  die "Can't locate $file in \@INC (hidden by HidePadWalker)\n" if $file eq 'PadWalker.pm';
  return;
};

1;
