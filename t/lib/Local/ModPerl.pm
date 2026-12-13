package Local::ModPerl;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(serve);

# Drives $r through the phases like httpd, for the main server (see t/lib/fake-mod_perl/README).
# $handler is the response handler; when it dies, the request ends with 500
# and the error in the notes, as mod_perl does.
sub serve($r, $handler) {
  _run($_, $r)
    for (Apache2::ServerUtil->server->handlers->{PerlPostReadRequestHandler} //
      [])->@*;

  if (
    !eval {
      $handler->($r);
      1;
    }
  ) {
    $r->status(500);
    $r->notes->set('error-notes' => $@);
  }

  $_->($r) for ($r->handlers->{PerlCleanupHandler} // [])->@*;
  $r->pool->destroy;
  return $r;
}

# Handlers given by name are packages with a handler sub, as for mod_perl
sub _run($handler, $r) {
  return $handler->($r) if ref $handler;
  return $handler->can('handler')->($r);
}

1;
