package Apache2::RequestUtil;
use Sentry::Internal::Base;

# See README; the methods of requests are in Apache2/RequestRec.pm

# The request being served, with PerlOptions +GlobalRequest
our $Request;

sub request($class) {
  return (
    $Request //
    die "Global \$r object is not available. Set:\n" .
      "\tPerlOptions +GlobalRequest\nin httpd.conf\n"
  );
}

1;
