package Sentry::Instrumentation::Patcher;
use Sentry::Internal::Base;

use B ();
use Exporter qw(import);
use Hash::Util::FieldHash qw(fieldhash);
use List::Util qw(any);
use mro ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Process ();
use Sentry::Internal::Reentrancy qw(enter);
use Scalar::Util qw(set_prototype);
use Sub::Util qw(set_subname);
use Sentry::Internal::Try qw(try_catch);

# Its wrappers sit between the application and the code it calls: carp,
# croak and DBIx::Class report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);
Sentry::Internal::Base::hide_from_dbix_class_carp(__PACKAGE__);

our @EXPORT_OK = qw(around when_loaded);

my %Pending; # module file => [callbacks]
my %Loading; # module file => true while the hook loads it itself
my %Original; # "Package::method" => original code ref
my %Inherited; # "Package::method" => true, wrapped where it was inherited
my %Wrapped; # "Package::method owner" => true
my %Imported; # "Package::function" => original, copies of wrapped ones
my $Hook_installed;

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__,
  \&_restore_all,
);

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
sub when_loaded($module, $cb) {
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
sub run_pending() {
  for my $file (grep { $INC{$_} && !$Loading{$_} } keys %Pending) {
    _run_callbacks($file);
  }
  return;
}

# Installs $wrapper around $package::$method once per owner (e.g. an
# integration class); wrappers of several owners stack. The wrapper receives
# the code ref it wraps first. %options: relocate_messages (default 1,
# see _from_statement), off for hot XS methods whose messages do not
# matter; records, a predicate called with the arguments: if false, the
# original runs in place of the wrapper, as without it (see _in_package);
# imported, for exported functions (see _redirect_imports).
sub around($package, $method, $wrapper, $owner = '', %options) {
  my $name = "${package}::$method";
  return if $Wrapped{"$name $owner"};

  my $found = $package->can($method) or
    die "Cannot patch $name: no such method\n";
  my $inherited = !_own_code($package, $method);
  $Inherited{$name} = true if $inherited && !$Original{$name};
  $Original{$name} //= $found;
  $Wrapped{"$name $owner"} = true;
  push @CARP_NOT, $package unless any { $_ eq $package } @CARP_NOT;

  # The wrapper of an inherited method shadows the parent's: what the parent
  # defines later (e.g. methods replacing themselves on their first call) is
  # looked up per call
  my $orig = $inherited ? _inherited($package, $method) : $found;

  # XS methods may have a prototype (FCGI's are ($)); a wrapper without it
  # makes perl warn about the mismatch
  my $code = _in_package(
    $package,
    B::svref_2object($found)->XSUB && ($options{relocate_messages} // true)
      ? _from_statement($wrapper, $orig)
      : sub { $wrapper->($orig, @_) },
    $options{records} && ($orig, $options{records}),
  );
  set_prototype(\&$code, prototype $found) if defined prototype $found;
  _install($package, $method, $code);
  _redirect_imports($found, $code) if $options{imported};
  return;
}

# Exporter copies a function into the packages importing it: those that
# imported it before it was wrapped would keep calling the original. Walks
# all packages, once per wrapped function.
sub _redirect_imports($orig, $code) {
  my @packages = ('main');
  my %seen;
  while (defined(my $package = shift @packages)) {
    my $stash = do {
      no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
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
sub _inherited($package, $method) {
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
sub _own_code($package, $name) {
  my $stash = do {
    no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
    \%{"${package}::"};
  };
  return _code_of($stash->{$name});
}

# Since perl 5.22 a stash may hold a sub without glob
sub _code_of($entry) {
  return ref \$entry eq 'GLOB'
    ? *{$entry}{CODE}
    : ref $entry eq 'CODE'
      ? $entry
      : undef;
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
# statement without a relay, which costs more than many methods called per
# row (DBI's fetch). The goto must be the last statement: older perls
# (5.34) give an XSUB the context of the goto op, void anywhere else.
sub _in_package($package, $code, $orig = undef, $records = undef) {
  my $line = __LINE__;
  my $failed = \&_records_failed;
  my $body = $records ? <<~'PERL' : '$code->(@_)';
    my $recorded = do {
      local ($@, $SIG{__DIE__});
      eval { !!$records->(@_) } // $failed->($records, $@);
    };
    return $code->(@_) if $recorded;
    goto &$orig
    PERL
  my $in_package = eval <<~"PERL"; ## no critic (BuiltinFunctions::ProhibitStringyEval)
    package $package;
    #line $line "${\ __FILE__}"
    sub { $body };
    PERL
  return $in_package // die "Cannot compile a wrapper in $package: $@";
}

# A predicate is the SDK's code: _in_package asks it in an eval, as the
# phases run (see Sentry::Internal::Phases). One that dies is logged once
# and takes the call as recorded, which the wrapper keeps from the
# application.
{
  my %failed;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    __PACKAGE__ . ' records',
    sub { %failed = () },
  );

  sub _records_failed($records, $error) {
    logger->error("A records predicate failed, the call is recorded: $error")
      if !$failed{$records}++;
    return true;
  }
}

# For integrations looking for the application's frame in caller(): the
# frames of wrappers in the wrapped package are in this file
sub is_wrapper_file($file) {
  return $file eq __FILE__;
}

# A relay is compiled once per statement, calls per row reuse it
use constant _MAX_RELAYS => 1000;

# The relays' frames, which stack traces leave out with the calls they make
use constant _RELAY => __PACKAGE__ . '::__RELAY__';

# caller(): $^H, ${^WARNING_BITS} and %^H of the place
use constant {
  _CALLER_HINTS => 8,
  _CALLER_WARNINGS => 9,
  _CALLER_HINT_HASH => 10,
};

# C code (e.g. DBI's RaiseError and PrintError) dies and warns "at" the Perl
# statement running, and checks the warnings in effect there: with the
# wrapper that would be the SDK's call of the original. It is called from a
# relay compiled at the application's statement instead, with its package
# and pragmas: messages name that statement, follow its `no warnings`, and
# perl calls the application's handlers from it, as without the SDK.
# Statements of one line may differ in their pragmas only, which caller()
# tells in its list anyway; %^H only matters to code of pragmas that read
# it, which the relay does not run.
sub _from_statement($wrapper, $orig) {
  my %relays; # place and pragmas of a statement => its relay

  # Called by the sub of _in_package
  return sub {
    my ($package, $file, $line, $hints, $warnings) =
      (caller 1)[0 .. 2, _CALLER_HINTS, _CALLER_WARNINGS];
    my $statement = join "\0", $package, $file, $line, $hints, $warnings // '';
    my $relay =
      $relays{$statement} //= do {
        %relays = () if keys %relays >= _MAX_RELAYS;
        _relay($orig, 2);
      };
    return $wrapper->($relay, @_);
  };
}

# The relay calling $orig from the statement $level frames out; $orig
# itself where none can be compiled: #line takes a file name with a quote
# unquoted, if it has no space. With $^W off, caller() tells warnings
# that follow $^W (perl -w) as such, not as those $^W turns on now.
sub _relay($orig, $level) {
  my ($package, $file, $line, $hints, $warnings, $hint_hash) = do {
    local $^W = 0;
    (caller $level)[0 .. 2, _CALLER_HINTS .. _CALLER_HINT_HASH];
  };
  my $name =
    $file !~ /["\n]/ ? qq{"$file"} : $file !~ /\s/ ? $file : return $orig;

  # $@ as it was, for the application
  my ($relay, $error);
  {
    local $@; ## no critic (Variables::RequireInitializationForLocalVars)
    $relay = eval <<~"PERL"; ## no critic (BuiltinFunctions::ProhibitStringyEval)
      package $package;
      BEGIN {
        (\$^H, \${^WARNING_BITS}, %^H)
          = (\$hints, \$warnings, %{ \$hint_hash // {} });
      }
      #line $line $name
      sub { \$orig->(\@_) }
      PERL
    $error = $@;
  }
  return set_subname(_RELAY, $relay) if $relay;

  logger->log(
    __PACKAGE__ .
      ": no relay for $file line $line, messages of C code name the" .
      " SDK's: $error",
  );
  return $orig;
}

sub is_relay($subroutine) {
  return $subroutine eq _RELAY;
}

# Takes all wrappers off, for tests: the integrations are installed again
sub _restore_all() {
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
  return;
}

sub _redefine($name, $code) {
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no warnings 'redefine'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  *{$name} = $code;
  return;
}

# The wrapper is anonymous: code naming the place of an error by the
# subroutines on the stack (DBIx::Class, Carp::Clan) skips anonymous ones
# and would otherwise name the wrapped method, which without the SDK has no
# frame of its own if it is XS. In the wrapped package, as the method was:
# Class::MOP and namespace::autoclean tell methods from imported functions
# by the package of their name.
sub _install($package, $method, $code) {
  my $name = "${package}::$method";
  _redefine($name, set_subname("${package}::__ANON__", $code));
  $Wrapped_method{$code} = $name;
  return;
}

# Code that names anonymous subroutines (e.g. the routes the application
# passes) must neither take a wrapper for one nor rename it for everyone
sub wrapped_method($code) {
  return ref $code eq 'CODE' ? $Wrapped_method{$code} : undef;
}

# Lets $package inherit the method again. Takes the whole glob, which
# holds nothing else for a method name.
sub _uninstall($package, $method) {
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  delete ${"${package}::"}{$method};
  return;
}

sub _install_hook() {
  return if $Hook_installed++;
  unshift @INC, \&_inc_hook;
  return;
}

sub _inc_hook($hook, $file) {
  return if !$Pending{$file};

  # Load the module through the rest of @INC, then patch it. Errors of the
  # module itself propagate to the application's require.
  {
    my $loading = enter(\$Loading{$file}) // return;
    require $file;
  }
  _run_callbacks($file);

  my $source = '1;';
  open my $fh, '<', \$source or die $!;
  return $fh;
}

sub _run_callbacks($file) {
  my $callbacks = delete $Pending{$file} or return;
  _run($file, $_) for $callbacks->@*;
  return;
}

sub _run($module, $cb) {
  try_catch($cb, sub ($error) {
    logger->error("Instrumenting $module failed: $error");
  });
  return;
}

sub _module_file($module) {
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

Whether the subroutine of a frame of C<caller()> is a relay, which calls
a wrapped XS method from the application's statement (see L</around>): the
next inner frame names that statement, but belongs to the SDK.

=head2 wrapped_method

  my $name = Sentry::Instrumentation::Patcher::wrapped_method($code);

The name of the method C<$code> wraps, undef if it is no wrapper. Wrappers
are anonymous subroutines of the wrapped package.

=head2 run_pending

Runs callbacks of modules that were loaded without passing the C<@INC> hook,
e.g. from a directory put in front of it after C<init>. Runs whenever a
root span starts (see C<before_start_root_span> of C<Sentry::Internal::Client::Core>).

=head2 around

  around($package, $method, sub ($orig, @args) { ... }, $owner, %options);

Wraps a method once per owner. Options: C<relocate_messages> (default 1)
calls XS methods from the caller's statement, whose place and pragmas
their messages and warnings follow;
C<records>, a predicate called with the arguments, lets calls it rejects
run the original alone, at no cost but the predicate (asked in an eval:
one that dies is logged once and the call recorded); C<imported>, for
functions modules export (e.g. C<http_request> of L<AnyEvent::HTTP>),
wraps the copies packages imported before, too.

=cut
