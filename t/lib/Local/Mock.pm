package Local::Mock;
use Sentry::Internal::Base;

use B    ();
use Carp qw(croak);
use Exporter 'import';
use Local::Spec  ();
use mro          ();
use Scalar::Util qw(set_prototype);
use Sub::Util    qw(set_subname);

our @EXPORT_OK = qw(stub spy wrap hide stub_env);

# Replaces methods and environment variables until the end of the example
# (or the group, from a before all hook): Local::Spec's on_finish restores
# them, whatever happens. Instead of `local *Package::method`, which
# leaves the method defined in the package afterwards, also where it was
# inherited or served by AUTOLOAD.
#
#   my $calls = stub('Sentry::Client', 'capture_event', sub ($self, @) { 'id' });
#   my $calls = spy('Sentry::Client', 'capture_event');    # calls through
#   wrap('HTTP::Tiny', 'post', sub ($post, @args) { ...; $post->(@args) });
#   hide('Mojo::Headers', 'header');    # as if it did not exist
#   $calls->calls;    # [[$client, $event, ...], ...]
#   stub_env(SENTRY_DSN => 'http://key@127.0.0.1/1', SENTRY_DEBUG => undef);

# Its calls: the arguments of each, oldest first
sub stub ($class, $method, $code) {
  croak 'stub needs a class, a method name and a code reference'
    if ref $code ne 'CODE';
  return _replace($class, $method, sub ($original) {$code});
}

# Calls what the method would call without the spy: its own code, the
# inherited method or AUTOLOAD, as found at the time of the call
sub spy ($class, $method) {
  return _replace(
    $class, $method,
    sub ($original) {
      sub { my $code = $original->(@_); goto &$code }
    }
  );
}

# Calls the code with what the method would call without it (as spy)
# and the arguments: e.g. to fail for some calls, or to look at the result
sub wrap ($class, $method, $code) {
  croak 'wrap needs a class, a method name and a code reference'
    if ref $code ne 'CODE';
  return _replace(
    $class, $method,
    sub ($original) {
      sub { $code->($original->(@_), @_) }
    }
  );
}

# Removes the class's own method, inherited ones and AUTOLOAD stay: e.g.
# for code that must cope with an older version of a library
sub hide ($class, $method) {
  my $own = _own_code($class, $method)
    // croak "${class}::$method is no method of its own to hide";
  Local::Spec::on_finish(sub { _install($class, $method, $own) });
  _restore($class, $method, undef);
  return;
}

sub _replace ($class, $method, $make) {
  croak "No class '$class' to replace $method of"
    if !defined $class || ref $class || !length $class;
  my $own = _own_code($class, $method);

  # A forward declaration (sub name;) is no code to call
  my $callable = $own && defined &$own ? $own : undef;
  my $original
    = sub (@args) { $callable // _inherited($class, $method, @args) };
  my $calls   = Local::Mock::Calls->new;
  my $code    = $make->($original);
  my $active  = !!1;
  my $wrapper = set_subname(
    "${class}::$method",
    sub {

      # Code compiled to call the method holds the wrapper after the
      # restore: it calls what the method is without the stub
      goto &{ $original->(@_) } if !$active;
      push $calls->{calls}->@*, [@_];
      goto &$code;
    }
  );

  # A function with a prototype (e.g. Time::HiRes::time) keeps it: perl
  # warns of a mismatch otherwise, and compiled calls rely on it
  set_prototype(\&$wrapper, prototype $own) if $own && defined prototype $own;
  Local::Spec::on_finish(sub {
    $active = !!0;
    _restore($class, $method, $own);
  });
  _install($class, $method, $wrapper);
  return $calls;
}

sub _own_code ($class, $method) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  my $glob = ${"${class}::"}{$method};
  return undef if !$glob || ref \$glob ne 'GLOB';
  return *{$glob}{CODE};
}

# What the method is for $class without the stub: the next definition
# after $class in the invocant's method order, as next::method finds it,
# or AUTOLOAD with $AUTOLOAD set as perl would. In $class's own order for
# an invocant of another class: DBI calls a driver's method with its
# handle, whose class has a method of the name dispatching back to the
# driver (which would recurse without end).
sub _inherited ($class, $method, @args) {
  my $invocant = ref $args[0] || $args[0];
  my $start    = defined $invocant
    && UNIVERSAL::isa($invocant, $class) ? $invocant : $class;
  my @order = mro::get_linear_isa($start)->@*;
  my $at    = 0;
  $at++ while $at < @order && $order[$at] ne $class;
  splice @order, 0, $at + 1;
  for my $parent (@order) {
    my $code = _own_code($parent, $method);
    return $code if $code && defined &$code;
  }
  my $autoload = $start->can('AUTOLOAD')
    or croak qq{Can't locate object method "$method" via package "$start"};
  my $package = B::svref_2object($autoload)->GV->STASH->NAME;
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  ${"${package}::AUTOLOAD"} = "${start}::$method";
  return $autoload;
}

sub _install ($class, $method, $code) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no warnings 'redefine';
  *{"${class}::$method"} = $code;
  return;
}

# The own code back, or none, so that inheritance and AUTOLOAD serve the
# method again; the glob's other slots (a package variable of the same
# name) stay
sub _restore ($class, $method, $own) {
  return _install($class, $method, $own) if $own;
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  my $stash = \%{"${class}::"};
  my $glob  = delete $stash->{$method} // return;
  for my $slot (qw(SCALAR ARRAY HASH IO FORMAT)) {
    my $value = *{$glob}{$slot} // next;
    next if $slot eq 'SCALAR' && !defined $$value;
    *{"${class}::$method"} = $value;
  }
  mro::method_changed_in($class);
  return;
}

# Sets (or, with undef, deletes) environment variables
sub stub_env (%variables) {
  my %saved = map { ($_ => [exists $ENV{$_}, $ENV{$_}]) } keys %variables;
  Local::Spec::on_finish(sub {
    for my $name (keys %saved) {
      my ($existed, $value) = $saved{$name}->@*;
      $existed ? ($ENV{$name} = $value) : delete $ENV{$name};
    }
  });
  for my $name (keys %variables) {
    defined $variables{$name}
      ? ($ENV{$name} = $variables{$name})
      : delete $ENV{$name};
  }
  return;
}

package Local::Mock::Calls;
use Sentry::Internal::Base;

sub new ($class) { bless { calls => [] }, $class }

# A copy: later calls must not change what the test holds
sub calls ($self) { [$self->{calls}->@*] }

1;
