# FastCGI loop as long-running CGI::Application services have it: the loop
# catches what the application dies with and answers 500 itself, and a run
# mode may ask the process to exit after its request.
use strict;
use warnings;
use lib '/app/lib', '/app/fcgi/lib';

use CGI::Fast;
use My::Shop::Account;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 1 });

while (my $q = CGI::Fast->new) {
  my $app;
  eval { $app = My::Shop::Account->new(QUERY => $q); $app->run; 1 } or do {
    warn "account: $@";
    print $q->header(-status => 500);
  };
  exit 0 if $app && $app->param('exit_after_request');
}
