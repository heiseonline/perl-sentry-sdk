use strict;
use warnings;

Sentry::SDK->capture_message('perlrun')
  if ($ENV{QUERY_STRING} // '') eq 'capture';

print "Content-Type: text/plain\n\n";
print "hello\n";
