package Lazy::Derived;
use strict;
use parent -norequire, 'Lazy::Base';
BEGIN {
  require Lazy::Base;
}

# Compiled after Lazy::Base has been loaded
sub derived_method {
  return 'derived';
}
1;
