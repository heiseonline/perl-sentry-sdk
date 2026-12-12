package Sentry::Instrumentation::Patcher;
use Sentry::Internal::Base;

use B                         ();
use Exporter                  qw(import);
use Hash::Util::FieldHash     qw(fieldhash);
use List::Util                qw(any);
use mro                       ();
use Sentry::Internal::Logger  qw(logger);
use Sentry::Internal::Process ();
use Scalar::Util              qw(set_prototype);
use Sub::Util                 qw(set_subname);
use Sentry::Internal::Try     qw(try_catch);
use Sentry::Internal::Signal  qw(is_skipped_running signal_handler);

# Its wrappers sit between the application and the code it calls: carp,
# croak and DBIx::Class report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);
Sentry::Internal::Base::hide_from_dbix_class_carp(__PACKAGE__);

our @EXPORT_OK = qw(around call_with_messages_at location_pattern when_loaded);

my %Pending;      # module file => [callbacks]
my %Loading;      # module file => 1 while the hook loads it itself
my %Original;     # "Package::method" => original code ref
my %Inherited;    # "Package::method" => 1, wrapped where it was inherited
my %Wrapped;      # "Package::method owner" => 1
my %Imported;     # "Package::function" => original, copies of wrapped ones
my $Hook_installed;
my %Relays;       # statement => relay, see _relay

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__, \&_restore_all);

# Wrapper => the method it wraps, see _install
fieldhash my %Wrapped_method;

# The wrapped packages: Carp looks through the wrapper's frames to the
# application's (see _in_package)
our @CARP_NOT;

# Runs $cb once $module is loaded: right away if it already is, otherwise
# after the application requires it. Integrations must neither load modules
# the application does not use nor depend on the order of `use` and init.
# A module the hook is loading is in %INC while it compiles, e.g. when an
# integration is loaded with a module the other one uses.
sub when_loaded ($module, $cb) {
  my $file = _module_file($module);

  if ($INC{$file} && !$Loading{$file}) {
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
  for my $file (grep { $INC{$_} && !$Loading{$_} } keys %Pending) {
    _run_callbacks($file);
  }
  return;
}

# Installs $wrapper around $package::$method once per owner (e.g. an
# integration class); wrappers of several owners stack. The wrapper receives
# the code ref it wraps first. %options: relocate_messages (default 1, see
# below), off for hot XS methods whose messages do not matter; records, a
# predicate called with the arguments: if false, the original runs in
# place of the wrapper, as without it (see _in_package); imported, for
# exported functions (see _redirect_imports).
sub around ($package, $method, $wrapper, $owner = '', %options) {
  my $name = "${package}::$method";
  return if $Wrapped{"$name $owner"};

  my $found = $package->can($method)
    or die "Cannot patch $name: no such method\n";
  my $inherited = !_own_code($package, $method);
  $Inherited{$name} = 1 if $inherited && !$Original{$name};
  $Original{$name} //= $found;
  $Wrapped{"$name $owner"} = 1;
  push @CARP_NOT, $package unless any { $_ eq $package } @CARP_NOT;

  # The wrapper of an inherited method shadows the parent's: what the parent
  # defines later (e.g. methods replacing themselves on their first call) is
  # looked up per call
  my $orig = $inherited ? _inherited($package, $method) : $found;

  # XS methods may have a prototype (FCGI's are ($)); a wrapper without it
  # makes perl warn about the mismatch
  my $code = _in_package(
    $package,
    B::svref_2object($found)->XSUB && ($options{relocate_messages} // 1)
    ? _relocating_messages($wrapper, $orig)
    : sub { $wrapper->($orig, @_) },
    $options{records} && ($orig, $options{records})
  );
  set_prototype(\&$code, prototype $found) if defined prototype $found;
  _install($package, $method, $code);
  _redirect_imports($found, $code) if $options{imported};
  return;
}

# Exporter copies a function into the packages importing it: those that
# imported it before it was wrapped would keep calling the original. Walks
# all packages, once per wrapped function.
sub _redirect_imports ($orig, $code) {
  my @packages = ('main');
  my %seen;
  while (defined(my $package = shift @packages)) {
    my $stash = do {
      no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
      \%{"${package}::"};
    };
    next if $seen{$stash}++;

    for my $name (keys $stash->%*) {
      if ($name =~ /\A(.+)::\z/) {
        push @packages, $package eq 'main' ? $1 : "${package}::$1";
        next;
      }

      my $imported = _code_of($stash->{$name});
      next if !$imported || $imported != $orig;
      $Imported{"${package}::$name"} //= $orig;
      _redefine("${package}::$name", $code);
    }
  }
  return;
}

# Calls the method $package inherits, as found at the time of the call. By
# goto, which leaves no frame: Carp and C code (see _in_package) see the
# caller as with the method itself.
sub _inherited ($package, $method) {
  return sub {
    my $isa = mro::get_linear_isa($package);
    for my $class ($isa->@[1 .. $#$isa], 'UNIVERSAL') {
      my $code = _own_code($class, $method) or next;
      goto &$code;
    }
    die qq{Can't locate object method "$method" via package "$package"\n};
  };
}

# The sub $package defines itself, without creating a glob
sub _own_code ($package, $name) {
  my $stash = do {
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    \%{"${package}::"};
  };
  return _code_of($stash->{$name});
}

# Since perl 5.22 a stash may hold a sub without glob
sub _code_of ($entry) {
  return
      ref \$entry eq 'GLOB' ? *{$entry}{CODE}
    : ref $entry eq 'CODE'  ? $entry
    :                         undef;
}

# Carp reports croak in a wrapped method where the method was called from a
# package that does not trust the wrapped one: for applications subclassing
# it (e.g. My::App of CGI::Application) one level further out, wherever
# they call the method from. Called from code of the wrapped package, $code
# keeps that: the wrapper's frames are hidden, this module's trusts the
# package (@CARP_NOT), the application trusts the package as before.
# Named after this file, so that stack traces leave the frame out.
# With $records, calls it does not record go to the original by goto,
# leaving no frame of the SDK: C code reports its messages at the caller's
# statement without relocation, which costs more than many methods called
# per row (DBI's fetch). The goto must be the last statement: older perls
# (5.34) give an XSUB the context of the goto op, void anywhere else.
sub _in_package ($package, $code, $orig = undef, $records = undef) {
  my $line = __LINE__;
  my $body
    = $records
    ? 'return $code->(@_) if $records->(@_); goto &$orig'
    : '$code->(@_)';
  my $in_package = eval <<~"PERL";    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    package $package;
    #line $line "${\ __FILE__}"
    sub { $body };
    PERL
  return $in_package // die "Cannot compile a wrapper in $package: $@";
}

# For integrations looking for the application's frame in caller(): the
# frames of wrappers in the wrapped package are in this file
sub is_wrapper_file ($file) {
  return $file eq __FILE__;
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
  my $shim_at   = location_pattern(__FILE__, $shim_line);

  # Called by the sub of _in_package
  return sub {
    my (undef, $file, $line) = caller 1;
    return call_with_messages_at($shim_at, $file, $line, $wrapper, $shim, @_);
  };
}

# Matches " at $file line $line" at the end of a message, as perl appends it
sub location_pattern ($file, $line) {
  return qr{
    \ at\ \Q$file\E\ line\ $line
    (?=(?:,\ <[^>]*>\ (?:line|chunk)\ \d+)?\.\n\z)
  }x;
}

# The relocation in effect and the handlers found before it, for the
# handlers below. Dynamically scoped per call rather than closures made per
# call: wrapped methods may be called per row (DBI's fetch).
## no critic (Variables::ProhibitPackageVars)
our ($Location, $Call_file, $Call_line, $Previous_die, $Previous_warn);
## use critic

# Calls $code->(@args) in the caller's context with the location
# $location (see location_pattern) in its warnings and errors replaced by
# $file and $line. Without signature: @args stay aliased to the caller's
# variables, which functions like IPC::Open3::open3 assign to.
sub call_with_messages_at {    ## no critic (Subroutines::RequireArgUnpacking)
  ## no critic (Variables::ProhibitLocalVars)
  local ($Location, $Call_file, $Call_line) = (shift, shift, shift);
  my $code = shift;

  # A relocating call inside another one finds the handlers below in
  # place: the application's are those the outer call found
  local ($Previous_die, $Previous_warn) = (
    _foreign($SIG{__DIE__},  \&_relocating_die)  // $Previous_die,
    _foreign($SIG{__WARN__}, \&_relocating_warn) // $Previous_warn,
  );
  local $SIG{__DIE__}  = \&_relocating_die;
  local $SIG{__WARN__} = \&_relocating_warn;
  ## use critic
  return $code->(@_);
}

sub _foreign ($handler, $own) {
  return ref $handler && $handler == $own ? undef : $handler;
}

# The message naming the place of the call in effect instead of the shim's,
# undef if it names no such place. Outside of a call (a handler the
# application saved and reinstalled), there is none.
sub _relocated ($message) {
  return undef if ref $message || !defined $Location;
  my $relocated = $message =~ s/$Location/ at $Call_file line $Call_line/r;
  return $relocated eq $message ? undef : $relocated;
}

# The handlers in effect before see the message as if perl gave it to them
# without the SDK: called by perl in this one's place, a relocated message
# from the application's statement (see _call_from_statement). As perl,
# this one skips a handler that is running already (see
# is_skipped_running). CORE::die: an override of die (CGI::Carp's) would
# treat the message as one more exception, e.g. stamp it once more.
sub _relocating_die {    ## no critic (Subroutines::RequireArgUnpacking)
  my $relocated = _relocated($_[0]);
  my $handler   = _idle(signal_handler($Previous_die));
  if (!defined $relocated) {
    goto &$handler if $handler;
    return;
  }
  _call_from_statement($handler, $relocated) if $handler;
  CORE::die $relocated;
}

# Without a handler, perl prints the warning: also from inside this one
sub _relocating_warn {    ## no critic (Subroutines::RequireArgUnpacking)
  my $relocated = _relocated($_[0]);
  my $handler   = _idle(signal_handler($Previous_warn));
  if (!defined $relocated) {
    goto &$handler if $handler;
    return warn $_[0];
  }
  return $handler
    ? _call_from_statement($handler, $relocated)
    : warn $relocated;
}

sub _idle ($handler) {
  return $handler && !is_skipped_running($handler) ? $handler : undef;
}

# The relay's frames, which stack traces leave out with the call it makes
use constant _RELAY => __PACKAGE__ . '::__RELAY__';

# caller(): $^H, ${^WARNING_BITS} and %^H of the place
use constant _CALLER_PRAGMAS => (8 .. 10);

# Calls $handler with $message from the application's statement that made
# the call in effect, in scalar context, as perl calls handlers: caller()
# in the handler names its package, place and pragmas. From the shim's
# frame, its frames would not match the message (e.g.
# Plack::Middleware::StackTrace takes the place off the message by them).
sub _call_from_statement ($handler, $message) {
  my $statement = _statement_frame();
  my $relay     = $statement && _relay($statement->@[0 .. 2, _CALLER_PRAGMAS])
    or return scalar $handler->($message);
  $relay->($handler, $message);
  return;
}

# One is compiled per statement, a C warning in a loop (e.g. DBI's
# PrintWarn per row) reuses it
use constant _MAX_RELAYS => 100;

sub _relay ($package, $file, $line, $hints, $warnings, $hint_hash) {
  # #line takes a name with a quote unquoted, if it has no space
  my $name
    = $file !~ /["\n]/ ? qq{"$file"} : $file !~ /\s/ ? $file : return undef;
  my $key = join "\0", $package, $file, $line, $hints, $warnings // '',
    map { ($_, $hint_hash->{$_} // '') } sort keys(($hint_hash // {})->%*);
  return $Relays{$key} if $Relays{$key};

  # $@ as at the die, for the handler
  my ($relay, $error);
  {
    local $@;                   ## no critic (Variables::RequireInitializationForLocalVars)
    $relay = eval <<~"PERL";    ## no critic (BuiltinFunctions::ProhibitStringyEval)
      package $package;
      BEGIN {
        (\$^H, \${^WARNING_BITS}, %^H)
          = (\$hints, \$warnings, %{ \$hint_hash // {} });
      }
      #line $line $name
      sub { my \$handler = shift; scalar \$handler->(\@_) }
      PERL
    $error = $@;
  }
  if (!$relay) {
    logger->log(__PACKAGE__
        . ": no relay for $file line $line, handlers"
        . " are called from the SDK's frame: $error");
    return undef;
  }
  %Relays = () if keys %Relays >= _MAX_RELAYS;
  return $Relays{$key} = set_subname(_RELAY, $relay);
}

sub is_relay ($subroutine) {
  return $subroutine eq _RELAY;
}

# The innermost frame of the statement the call in effect is made from
sub _statement_frame () {
  for (my $level = 1; my @frame = caller $level; $level++) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    return \@frame if $frame[1] eq $Call_file && $frame[2] == $Call_line;
  }
  return undef;
}

# Takes all wrappers off, for tests: the integrations are installed again
sub _restore_all () {
  for my $name (keys %Original) {
    my ($package, $method) = $name =~ /^(.+)::(\w+)$/;
    my $orig = delete $Original{$name};
    if (delete $Inherited{$name}) {
      _uninstall($package, $method);
    } else {
      _redefine($name, $orig);
    }
  }
  _redefine($_, delete $Imported{$_}) for keys %Imported;
  %Pending = ();
  %Wrapped = ();
  %Relays  = ();
  return;
}

sub _redefine ($name, $code) {
  no strict 'refs';          ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  *{$name} = $code;
  return;
}

# The wrapper is anonymous: code naming the place of an error by the
# subroutines on the stack (DBIx::Class, Carp::Clan) skips anonymous ones
# and would otherwise name the wrapped method, which without the SDK has no
# frame of its own if it is XS. In the wrapped package, as the method was:
# Class::MOP and namespace::autoclean tell methods from imported functions
# by the package of their name.
sub _install ($package, $method, $code) {
  my $name = "${package}::$method";
  _redefine($name, set_subname("${package}::__ANON__", $code));
  $Wrapped_method{$code} = $name;
  return;
}

# Code that names anonymous subroutines (e.g. the routes the application
# passes) must neither take a wrapper for one nor rename it for everyone
sub wrapped_method ($code) {
  return ref $code eq 'CODE' ? $Wrapped_method{$code} : undef;
}

# Lets $package inherit the method again. Takes the whole glob, which
# holds nothing else for a method name.
sub _uninstall ($package, $method) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  delete ${"${package}::"}{$method};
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
  {
    local $Loading{$file} = 1;    ## no critic (Variables::ProhibitLocalVars)
    require $file;
  }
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

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation::Patcher - Install method wrappers once modules are loaded

=head1 DESCRIPTION

What L<Sentry::Integration::Base/"patch"> is built on.

Public API for custom instrumentation, see
L<Sentry::Instrumentation/"STABILITY">.

=head1 FUNCTIONS

=head2 when_loaded

  when_loaded('Some::Module' => sub { ... });

Runs the callback right away if the module is loaded, otherwise after the
application loaded it (via an C<@INC> hook). Never loads the module.

=head2 is_wrapper_file

  next if Sentry::Instrumentation::Patcher::is_wrapper_file($file);

Whether a frame of C<caller()> belongs to a wrapper, although its package
is the wrapped one: wrappers are called from code compiled in that package,
so that Carp reports errors where it would without them.

=head2 is_relay

  my $relayed = Sentry::Instrumentation::Patcher::is_relay($subroutine);

Whether the subroutine of a frame of C<caller()> is the relay calling a
C<__DIE__> or C<__WARN__> handler from the application's statement (see
L</call_with_messages_at>): the next inner frame names that statement, but
belongs to the SDK.

=head2 wrapped_method

  my $name = Sentry::Instrumentation::Patcher::wrapped_method($code);

The name of the method C<$code> wraps, undef if it is no wrapper. Wrappers
are anonymous subroutines of the wrapped package.

=head2 location_pattern

  my $at = location_pattern(__FILE__, __LINE__ + 1);

A pattern matching the location perl appends to warnings and errors raised
at that line.

=head2 call_with_messages_at

  call_with_messages_at($at, $file, $line, $code, @args);

Calls C<< $code->(@args) >> in the caller's context; warnings and errors
naming the location C<$at> name C<$file> and C<$line> instead, e.g. the
application's statement that called a wrapper. Handlers of C<__WARN__> and
C<__DIE__> get the relocated messages, called from that statement as perl
calls them without the SDK (see L</is_relay>); other messages reach them
as perl calls them.

=head2 run_pending

Runs callbacks of modules that were loaded without passing the C<@INC> hook,
e.g. from a directory put in front of it after C<init>. Runs whenever a
root span starts (see C<before_start_root_span> of C<Sentry::Internal::Client::Core>).

=head2 around

  around($package, $method, sub ($orig, @args) { ... }, $owner, %options);

Wraps a method once per owner. Options: C<relocate_messages> (default 1)
makes messages of C code in XS methods name the caller's statement;
C<records>, a predicate called with the arguments, lets calls it rejects
run the original alone, at no cost but the predicate; C<imported>, for
functions modules export (e.g. C<http_request> of L<AnyEvent::HTTP>),
wraps the copies packages imported before, too.

=cut
