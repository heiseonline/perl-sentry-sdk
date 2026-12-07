package Bench::DeepStack;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(deep_die);

# A stack as a web application's error has it: its own subroutines,
# called through library code (framework dispatch, ORM, templating), each
# with typical variables: a request's hash, an object, a long string, a
# list of records. The library frames' package is made library code with
# in_app_exclude, see Bench::Cases.
use constant LIBRARY_PACKAGE => 'Bench::DeepStack::Library';

# Dies $depth application frames deep, each called through a library frame:
# 2 * $depth frames in all
sub deep_die ($depth) {
  return Bench::DeepStack::Library::dispatch(\&Bench::DeepStack::App::handle,
    $depth - 1, {});
}

package Bench::DeepStack::Customer;    ## no critic (Modules::ProhibitMultiplePackages)

sub new ($class, %fields) { return bless {%fields}, $class }

package Bench::DeepStack::App;         ## no critic (Modules::ProhibitMultiplePackages)

sub handle ($depth) {
  my %request = (
    method  => 'POST',
    path    => "/orders/$depth",
    headers => {
      'Content-Type' => 'application/json',
      'User-Agent'   => 'Mozilla/5.0 (X11; Linux x86_64) Firefox/120.0',
      Accept         => '*/*',
    },
    query => { page => 2, per_page => 50, sort => 'created_at' },
  );
  my $customer = Bench::DeepStack::Customer->new(
    id      => 4711,
    name    => 'Erika Mustermann',
    address =>
      { street => 'Hauptstr. 1', city => 'Hannover', zip => '30625' },
  );
  my $body = 'x' x 4000;
  my @items
    = map { { sku => "SKU-$_", quantity => $_, price => 9.99 * $_ } } 1 .. 20;
  my $total = 0;
  $total += $_->{price} for @items;

  die "order failed\n" if !$depth;
  return Bench::DeepStack::Library::dispatch(\&handle, $depth - 1,
    { route => $request{path}, customer => $customer->{id} });
}

package Bench::DeepStack::Library;    ## no critic (Modules::ProhibitMultiplePackages)

sub dispatch ($action, $argument, $stash) {
  my $self  = { app => 'bench', routes => [1 .. 30], config => { debug => 0 } };
  my @hooks = qw(before_dispatch around_action after_dispatch);
  return $action->($argument);
}

1;
