package Sentry::Integration::Patcher;
use Sentry::Base;

use B              ();
use Exporter       qw(import);
use List::Util     qw(any);
use Sentry::Logger qw(logger);
use Scalar::Util   qw(set_prototype);
use Sub::Util      qw(set_subname);
use Sentry::Try    qw(try_catch);
use Sentry::Util   qw(signal_handler);

# Its wrappers sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(around restore_all when_loaded);

my %Pending;     # module file => [callbacks]
my %Loading;     # module file => 1 while the hook loads it itself
my %Original;    # "Package::method" => original code ref
my %Wrapped;     # "Package::method owner" => 1
my $Hook_installed;

# Packages whose code calls their own wrapped methods (e.g. Redis' AUTOLOADed
# commands calling the patched __std_cmd): croak in them names the
# application's line, as without the wrapper, if the wrapper trusts them.
# Only the wrapped packages themselves, not their subclasses.
our @CARP_NOT;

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

# Installs $wrapper around $package::$method once per owner (e.g. an
# integration class); wrappers of several owners stack. The wrapper receives
# the code ref it wraps first. %options: relocate_messages (default 1, see
# below), off for hot XS methods whose messages do not matter.
sub around ($package, $method, $wrapper, $owner = '', %options) {
  my $name = "${package}::$method";
  return if $Wrapped{"$name $owner"};

  my $orig = $package->can($method)
    or die "Cannot patch $name: no such method\n";
  $Original{$name} //= $orig;
  $Wrapped{"$name $owner"} = 1;
  push @CARP_NOT, $package unless any { $_ eq $package } @CARP_NOT;

  # XS methods may have a prototype (FCGI's are ($)); a wrapper without it
  # makes perl warn about the mismatch
  my $code
    = B::svref_2object($orig)->XSUB && ($options{relocate_messages} // 1)
    ? _relocating_messages($wrapper, $orig)
    : sub { $wrapper->($orig, @_) };
  set_prototype(\&$code, prototype $orig) if defined prototype $orig;
  _install($package, $method, $code);
  return;
}

# C code (e.g. DBI's RaiseError and PrintError) dies and warns "at" the Perl
# statement running, which with the wrapper is the SDK's call of the
# original: the shim below. Messages naming the shim's line name the
# caller's statement again, as without the SDK; those of the SDK's own code
# and of callbacks of the application (e.g. HandleError) are left alone.
# Assignments to $SIG{__DIE__} or $SIG{__WARN__} during the call last only
# as long as the call.
sub _relocating_messages ($wrapper, $orig) {
  my $shim_line = __LINE__ + 1;
  my $shim      = sub { $orig->(@_) };
  my $shim_at   = qr{
    \ at\ \Q@{[__FILE__]}\E\ line\ $shim_line
    (?=(?:,\ <[^>]*>\ (?:line|chunk)\ \d+)?\.\n\z)
  }x;

  return sub {
    my (undef, $file, $line) = caller;
    my $relocate = sub ($message) {
      return
        ref $message ? $message : $message =~ s/$shim_at/ at $file line $line/r;
    };

    my ($previous_die, $previous_warn) = @SIG{qw(__DIE__ __WARN__)};
    local $SIG{__DIE__} = sub ($message, @) {
      $message = $relocate->($message);
      if (my $handler = signal_handler($previous_die)) {
        $handler->($message);
      }
      die $message;
    };
    local $SIG{__WARN__} = sub ($message, @) {
      $message = $relocate->($message);
      my $handler = signal_handler($previous_warn);
      return $handler ? $handler->($message) : warn $message;
    };
    return $wrapper->($shim, @_);
  };
}

# For tests
sub restore_all () {
  for my $name (keys %Original) {
    my ($package, $method) = $name =~ /^(.+)::(\w+)$/;
    _install($package, $method, delete $Original{$name});
  }
  %Pending = ();
  %Wrapped = ();
  return;
}

sub _install ($package, $method, $code) {
  my $name = "${package}::$method";
  no strict 'refs';          ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  *{$name} = set_subname($name, $code);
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
  local $Loading{$file} = 1;    ## no critic (Variables::ProhibitLocalVars)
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
  try_catch($cb,
    sub ($error) { logger->error("Instrumenting $module failed: $error") });
  return;
}

sub _module_file ($module) {
  return $module =~ s{::}{/}gr . '.pm';
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Patcher - Internal: install method wrappers once modules are loaded

=head1 DESCRIPTION

Internal API of L<Sentry::Integration::Base/"patch">. Not meant to be used
directly.

=head1 FUNCTIONS

=head2 when_loaded

  when_loaded('Some::Module' => sub { ... });

Runs the callback right away if the module is loaded, otherwise after the
application loaded it (via an C<@INC> hook). Never loads the module.

=head2 run_pending

Runs callbacks of modules that were loaded without passing the C<@INC> hook,
e.g. from a directory put in front of it after C<init>.

=head2 around

  around($package, $method, sub ($orig, @args) { ... });

Wraps a method once.

=head2 restore_all

Removes all wrappers. For tests.

=cut
