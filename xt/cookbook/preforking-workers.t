use FindBin ();
use lib "$FindBin::RealBin/lib", "$FindBin::RealBin/../../t/lib";
use Local::Spec;

use File::Temp    qw(tempfile);
use Local::Recipe qw(recipe);

# In a process of its own: this one has the client loaded already. The
# worker reports whether the client code came from the parent and leaves
# without the flush at exit, which would send.
my $Program = <<'PERL';
use Sentry::Internal::Base;
use POSIX       ();
use Sentry::SDK ();

my ($workers, $dsn) = (1, 'https://public@o1.ingest.example.com/1');
my $before_init;
{
  no warnings 'redefine';
  my $init = \&Sentry::SDK::init;
  *Sentry::SDK::init = sub (@args) {
    $before_init = !!$INC{'Sentry/Client.pm'};
    return $init->(@args);
  };
}

sub serve_requests () {
  print 'worker: ', join(' ', $before_init ? 1 : 0,
    Sentry::SDK->get_client->is_active ? 1 : 0), "\n";
  STDOUT->flush;
  POSIX::_exit(0);
}

RECIPE
wait;
print 'parent: ', join(' ', $INC{'Sentry/Client.pm'} ? 1 : 0,
  Sentry::SDK->get_client->is_active ? 1 : 0), "\n";
PERL

describe 'Recipe: share the SDK with the workers of a preforking server' =>
  sub {
    it 'loads the client in the parent, which initializes nothing' => sub {
      my ($fh, $file) = tempfile(UNLINK => 1);
      print $fh $Program =~ s/RECIPE/recipe('preforking-workers')/er;
      close $fh;
      my $lib = "$FindBin::RealBin/../../lib";
      my @out = sort split /\n/, `$^X -I$lib $file 2>&1`;

      # Loaded before the worker's init, client only in the worker
      is_deeply \@out, ['parent: 1 0', 'worker: 1 1'];
    };
  };

runtests;
