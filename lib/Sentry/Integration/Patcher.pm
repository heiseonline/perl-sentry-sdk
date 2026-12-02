package Sentry::Integration::Patcher;
use Mojo::Base -strict, -signatures;

use Exporter qw(import);
use Mojo::Util 'monkey_patch';
use Sentry::Logger 'logger';
use Try::Tiny;

our @EXPORT_OK = qw(around restore_all when_loaded);

my %Pending;     # module file => [callbacks]
my %Loading;     # module file => 1 while the hook loads it itself
my %Original;    # "Package::method" => original code ref
my $Hook_installed;

# Runs $cb once $module is loaded: right away if it already is, otherwise
# after the application requires it. Integrations must neither load modules
# the application does not use nor depend on the order of `use` and init.
sub when_loaded ($module, $cb) {
  my $file = _module_file($module);

  if ($INC{$file}) {
    _run($module, $cb);
    return;
  }

  push $Pending{$file}->@*, $cb;
  _install_hook();
  return;
}

# Modules found through a directory put in front of the hook (`use lib`
# after init) never pass the hook; catch up with them here
sub run_pending () {
  for my $file (grep { $INC{$_} } keys %Pending) {
    _run_callbacks($file);
  }
  return;
}

# Installs $wrapper around $package::$method once. The wrapper receives the
# original code ref first.
sub around ($package, $method, $wrapper) {
  my $name = "${package}::$method";
  return if $Original{$name};

  my $orig = $package->can($method)
    or die "Cannot patch $name: no such method\n";
  $Original{$name} = $orig;

  monkey_patch $package, $method => sub { $wrapper->($orig, @_) };
  return;
}

# For tests
sub restore_all () {
  for my $name (keys %Original) {
    my ($package, $method) = $name =~ /^(.+)::(\w+)$/;
    monkey_patch $package, $method => delete $Original{$name};
  }
  %Pending = ();
  return;
}

sub _install_hook () {
  return if $Hook_installed++;
  unshift @INC, \&_inc_hook;
  return;
}

sub _inc_hook ($hook, $file) {
  return if !$Pending{$file} || $Loading{$file};

  # Load the module through the rest of @INC, then patch it. Errors of the
  # module itself propagate to the application's require.
  local $Loading{$file} = 1;
  require $file;
  _run_callbacks($file);

  my $source = '1;';
  open my $fh, '<', \$source or die $!;
  return $fh;
}

sub _run_callbacks ($file) {
  my $callbacks = delete $Pending{$file} or return;
  _run($file, $_) for $callbacks->@*;
  return;
}

sub _run ($module, $cb) {
  try {
    $cb->();
  } catch {
    logger->error("Instrumenting $module failed: $_");
  };
  return;
}

sub _module_file ($module) {
  return $module =~ s{::}{/}gr . '.pm';
}

1;
