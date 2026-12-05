package My::Handler;

# A response handler of its own, as mod_perl applications write them
use strict;
use warnings;

use Apache2::Const -compile => qw(OK);
use Apache2::RequestIO  ();
use Apache2::RequestRec ();
use Apache2::SubRequest ();
use Apache2::Connection ();
use Sentry::SDK         ();
use Time::HiRes         ();

sub handler {
  my ($r) = @_;
  my $path = $r->uri;

  die "handler died\n"
    if $path eq '/handler/dies' || $path eq '/handler/error-page';

  if ($path eq '/handler/captures') {
    eval { die "reported\n" };
    Sentry::SDK->capture_exception($@);
    die $@;
  }

  if ($path eq '/handler/redirect') {
    $r->internal_redirect('/registry/dies.pl');
    return Apache2::Const::OK;
  }

  $r->content_type('text/plain');

  # Writes until the client, which went away, is noticed to be gone
  if ($path eq '/handler/slow') {
    Time::HiRes::sleep(0.5);
    for (1 .. 50) {
      $r->print('x' x 65536);
      $r->rflush;
      last if $r->connection->aborted;
    }
    return Apache2::Const::OK;
  }

  $r->print("handled\n");
  return Apache2::Const::OK;
}

1;
