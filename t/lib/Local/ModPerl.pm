package Local::ModPerl;
use Sentry::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(serve);

# Drives $r through the phases like httpd, for the main server (see t/lib/fake-mod_perl/README).
# $handler is the response handler; when it dies, the request ends with 500
# and the error in the notes, as mod_perl does.
sub serve ($r, $handler) {
  $_->($r)
    for (Apache2::ServerUtil->server->handlers->{PerlPostReadRequestHandler}
      // [])->@*;

  if (!eval { $handler->($r); 1 }) {
    $r->status(500);
    $r->notes->set('error-notes' => $@);
  }

  $_->($r) for ($r->handlers->{PerlCleanupHandler} // [])->@*;
  $r->pool->destroy;
  return $r;
}

1;
