package Sentry::Internal::Base;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)

use B ();
use Carp qw(croak);
use mro ();
use Sentry::Internal::Boolean qw(true);
use Sub::Util qw(set_subname);

# Only what the SDK uses; a bundle like ':5.16' would bring `switch`, which
# is deprecated. unicode_strings: string operations independent of the
# internal encoding.
use constant _FEATURES => qw(signatures state unicode_strings);

# The SDK must not dictate the application's version of an object system, so
# its classes get by with this: a constructor and accessors with defaults.
# Attributes are hash entries, so moving to perl's `class` feature later
# only changes the declarations.

my %Declared; # classes made by import, i.e. of the SDK
my %Unknown_arguments; # package => die, warn or code, for it and its subclasses
my %Check; # class => { policy, known arguments }; new is hot

sub import($class, $base = undef) {
  # Not for `use` of the classes inheriting it
  return if $class ne __PACKAGE__;

  my $caller = caller;
  {
    no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
    *{"${caller}::$_"} = \&{"Sentry::Internal::Boolean::$_"} for qw(false true);
  }

  if (defined $base) {
    $base = __PACKAGE__ if $base eq '-base';
    require (($base =~ s{::}{/}gr) . '.pm') unless $base->can('new');

    $Declared{$caller} = true;
    %Check = ();
    no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
    push @{"${caller}::ISA"}, $base;
    *{"${caller}::has"} = set_subname("${caller}::has", sub ($names, @spec) {
      croak "has $names: key => value pairs after the name" if @spec % 2;
      _attr($caller, $names, { @spec });
    });
  }

  strict->import;
  warnings->import;
  feature->import(_FEATURES);
  warnings->unimport('experimental::signatures');
  return;
}

# Imported functions (and `has`) are callable as methods of the package
# that imported them, e.g. Sentry::Scope->try_catch. Public packages remove
# them once compiled; the calls compiled until then hold the functions
# themselves and keep working.
sub clean_namespace($package) {
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  my $stash = \%{"${package}::"};
  for my $name (keys $stash->%*) {
    next if $name eq 'import' || ref \$stash->{$name} ne 'GLOB';
    my $code = *{$stash->{$name}}{CODE} or next;
    next if !_is_import($package, $name, $code);

    # Only the subroutine: a variable of the same name stays
    my $glob = delete $stash->{$name};
    for my $slot (qw(SCALAR ARRAY HASH IO)) {
      my $ref = *{$glob}{$slot} // next;
      next if $slot eq 'SCALAR' && !defined $$ref;
      *{"${package}::$name"} = $ref;
    }
  }
  return;
}

# A named subroutine of another package, or the declarator `has`
sub _is_import($package, $name, $code) {
  return true if $name eq 'has';
  my $gv = B::svref_2object($code)->GV;
  return $gv->NAME eq $name && $gv->STASH->NAME ne $package;
}

# For packages whose subroutines wrap the application's calls: Carp skips
# their frames, so carp and croak report the application's code as without
# the SDK. Full stack traces (confess) still show them.
sub hide_from_carp($package) {
  ## no critic (Variables::ProhibitPackageVars)
  $Carp::Internal{$package}++;
  return;
}

# DBIx::Class::Carp skips frames by a class method of their package, its
# only interface for it: those of the SDK, from the package's frames on.
# A sub of the package's own (a closure: a new one for each), which
# clean_namespace keeps.
sub hide_from_dbix_class_carp($package) {
  my $name = "${package}::_skip_namespace_frames";
  my $pattern = '^Sentry::';
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  *{$name} = set_subname($name, sub ($) { $pattern });
  return;
}

# Unknown arguments are mistakes, e.g. a misspelt name that would silently
# do nothing: see unknown_arguments. Required and isa are checked here
# only, so that accessors cost no more than a hash lookup.
sub new($class, @args) {
  my $self = bless { @args == 1 ? $args[0]->%* : @args }, ref $class || $class;
  my $check = $Check{ref $self} // _check(ref $self);

  if ($check->{policy}) {
    my @unknown = grep { !$check->{known}{$_} } keys $self->%*;
    _reject_unknown($self, $check->{policy}, sort @unknown) if @unknown;
  }
  _construct($self, $check) if $check->{construct};
  return $self;
}

sub _construct($self, $check) {
  my @missing = grep { !defined $self->{$_} } $check->{required}->@*;
  croak ref($self) . ": missing required arguments @missing" if @missing;

  # Without Sentry::Internal::Try, which is built on this module
  local $@ = $@;
  for my $isa ($check->{isa}->@*) {
    my ($name, $validator) = $isa->@*;
    my $value = $self->{$name} // next;
    next if eval {
      $self->{$name} = $validator->($value);
      1;
    };
    require Sentry::Internal::Value;
    croak ref($self) .
      ": invalid argument $name, " .
      Sentry::Internal::Value::described($value) .
      ': ' .
      ($@ =~ s/\n\z//r);
  }

  for my $default ($check->{defaults}->@*) {
    my ($name, $value) = $default->@*;
    next if exists $self->{$name};
    $self->{$name} = ref $value ? $value->($self) : $value;
  }
  return;
}

# The names the constructor takes: the attributes, not the methods (e.g.
# setup of an integration is no option). Classes taking others override it.
sub arguments($class) {
  return attributes($class);
}

# What the constructors of a package and its subclasses do with unknown
# arguments: die, or warn (once per class and names) and leave them out,
# or call a code ref with the class and the names, which dies its own way.
# Classes of the SDK die by default; subclasses the application makes (e.g.
# of Sentry::Transport, with `use parent`) take what they like.
sub unknown_arguments($package, $policy) {
  croak "Unknown arguments either die or warn (or a code ref decides), not $policy"
    if ref $policy ne 'CODE' && $policy ne 'die' && $policy ne 'warn';
  $Unknown_arguments{$package} = $policy;
  %Check = ();
  return;
}

sub _check($class) {
  return $Check{$class} //= do {
    my $policy = $Declared{$class} ? 'die' : undef;
    for my $ancestor (mro::get_linear_isa($class)->@*) {
      next if !$Unknown_arguments{$ancestor};
      $policy = $Unknown_arguments{$ancestor};
      last;
    }
    # Not asked of classes taking anything: theirs may mean another thing
    my %known = $policy ? map { ($_ => true) } $class->arguments : ();

    my %spec = _specs($class);
    my @names = sort keys %spec;
    my %check = (
      policy => $policy,
      known => \%known,
      required => [grep { $spec{$_}{required} } @names],
      isa => [map { [$_, $spec{$_}{isa}] } grep { $spec{$_}{isa} } @names],
      defaults => [
        map { [$_, $spec{$_}{default}] }
          grep {
            exists $spec{$_}{default} &&
              $spec{$_}{is} ne 'lazy' &&
              !($spec{$_}{is} eq 'rw' && ref $spec{$_}{default})
          }
          @names,
      ],
    );
    $check{construct} =
      !!($check{required}->@* || $check{isa}->@* || $check{defaults}->@*);
    \%check;
  };
}

{
  # Bounded: span contexts may take their keys from data
  my %warned;
  use constant _MAX_WARNINGS => 100;

  sub _reject_unknown($self, $policy, @unknown) {
    my $class = ref $self;
    $policy->($class, @unknown) if ref $policy eq 'CODE';
    croak "$class: unknown arguments @unknown" if $policy ne 'warn';

    delete $self->@{@unknown};
    my $key = "$class @unknown";
    return if $warned{$key} || keys %warned >= _MAX_WARNINGS;
    $warned{$key} = true;
    require Sentry::Internal::Logger; # a class itself
    Sentry::Internal::Logger::logger()->warn(
      "$class: ignoring unknown arguments @unknown",
    );
    return;
  }
}

# class => { name => the declaration of an attribute it declared with has }
my %Attributes;

# The attributes a class and its ancestors declared with `has`: what its
# constructor may be given (methods are no attributes)
sub attributes($class) {
  my %names = _specs($class);
  my @sorted = sort keys %names;
  return @sorted;
}

# name => declaration, the nearest class's winning
sub _specs($class) {
  my %specs;
  for my $ancestor (reverse mro::get_linear_isa($class)->@*) {
    %specs = (%specs, ($Attributes{$ancestor} // {})->%*);
  }
  return %specs;
}

sub _defines($class, $name) {
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return defined &{"${class}::$name"};
}

use constant _IS => { map { ($_ => true) } qw(ro rw lazy) };
use constant _SPEC_KEYS => { map { ($_ => true) } qw(is required isa default) };

# is: ro (default), rw, or lazy: read-only, the default built when first
# read. A default is a constant or a code ref called with the object: in
# the constructor, but when first read for lazy and rw attributes (a
# setter may come first). required: the constructor dies without a
# defined value. isa: a validator (see Sentry::Internal::Type), applied
# by the constructor to defined values, which keeps what it returns.
sub _attr($class, $names, $spec) {
  my @unknown = grep { !_SPEC_KEYS->{$_} } sort keys $spec->%*;
  croak "has: unknown keys @unknown" if @unknown;
  my %spec = (is => 'ro', $spec->%*);
  croak qq{has: is takes ro, rw or lazy, not "$spec{is}"} if !_IS->{$spec{is}};
  croak 'Default has to be a code reference or constant value'
    if ref $spec{default} && ref $spec{default} ne 'CODE';
  croak 'A lazy attribute needs a code reference as default'
    if $spec{is} eq 'lazy' && ref $spec{default} ne 'CODE';
  croak 'A required attribute takes no default'
    if $spec{required} && exists $spec{default};
  croak 'isa has to be a code reference'
    if exists $spec{isa} && ref $spec{isa} ne 'CODE';

  for my $name (ref $names ? $names->@* : $names) {
    croak qq{Attribute "$name" invalid} unless $name =~ /\A[a-zA-Z_]\w*\z/;

    # A method of that name the class wrote itself is the accessor: `has`
    # only declares the attribute then
    my $declared = $Attributes{$class}{$name};
    if (
      ($declared && $declared->{own}) || (!$declared && _defines($class, $name))
    ) {
      croak qq{Attribute "$name" has an accessor of its own, it takes no default}
        if exists $spec{default};
      %Check = ();
      $Attributes{$class}{$name} = { %spec, own => true };
      next;
    }

    %Check = ();
    $Attributes{$class}{$name} = \%spec;
    no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
    *{"${class}::$name"} = set_subname(
      "${class}::$name",
      _accessor($class, $name, \%spec),
    );
  }
  return;
}

# The accessors go without signatures, which would cost on every hot path
sub _accessor($class, $name, $spec) {
  my $default = $spec->{default};
  if ($spec->{is} eq 'rw') {
    return sub {
      if (@_ > 1) {
        $_[0]{$name} = $_[1];
        return $_[0];
      }
      return $_[0]{$name} if !ref $default || exists $_[0]{$name};
      return $_[0]{$name} = $default->($_[0]);
    };
  }

  # A code default of a read-only attribute is built by the constructor,
  # or by the accessor when another default reads it first: in any order
  my $read_only = "$class->$name is read-only";
  return sub {
    croak $read_only if @_ > 1;
    return exists $_[0]{$name}
      ? $_[0]{$name}
      : ($_[0]{$name} = $default->($_[0]));
  } if ref $default;

  return sub {
    croak $read_only if @_ > 1;
    return $_[0]{$name};
  };
}

# Its subclasses would inherit them as methods
clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Base - Internal: base class and pragmas of the SDK's modules

=head1 SYNOPSIS

  package Sentry::Foo;
  use Sentry::Internal::Base -base;    # or: use Sentry::Internal::Base 'Sentry::Parent';

  has 'name';                                        # read-only
  has dsn     => (required => true, isa => instance_of('Sentry::DSN'));
  has timeout => (isa => POSITIVE_NUMBER, default => 2);
  has items   => (is => 'lazy', default => sub ($self) { [] });
  has count   => (is => 'rw',   default => 0);

  # Just strict, warnings and signatures
  package Sentry::Bar;
  use Sentry::Internal::Base;

=head1 DESCRIPTION

Internal. Enables C<strict>, C<warnings> and the features C<signatures>
(without the experimental warning of perls before 5.36), C<state> and
C<unicode_strings> and imports C<true> and C<false> (see
L<Sentry::Internal::Boolean>); with C<-base> or a base class, makes the caller a class with a constructor and C<has>.

C<Sentry::Internal::Base::attributes($class)> returns the names of the attributes
the class and its ancestors declared with C<has>, sorted.

The constructor of a class declared with C<Sentry::Internal::Base> dies (with
L<Carp/croak>) on arguments that are no attribute: a misspelt name would
silently do nothing. C<unknown_arguments($package, 'warn')> makes the
constructors of a package and its subclasses leave them out with a
warning instead (once per class and names), for classes the application
creates from data of its own (spans); C<unknown_arguments($package, 'die')>
extends the check to subclasses made without C<Sentry::Internal::Base> (integrations
of the application). Other subclasses made without it take any argument.
C<unknown_arguments($package, sub ($class, @names) { ... })> rejects
them with an error of the class's own: the code dies. Classes taking
arguments other than their attributes override the class method
C<arguments>, which returns the names the constructor takes.

C<clean_namespace($package)> removes the functions a public package
imported, and C<has>, once it is compiled: they would be callable as its
methods. Calls compiled before keep working.

C<hide_from_carp($package)> makes L<Carp> skip the frames of a package
whose subroutines wrap calls of the application;
C<hide_from_dbix_class_carp($package)> makes L<DBIx::Class::Carp> skip
those of the SDK from the package's frames on.

C<has> declares attributes, by name or a list of names, with these keys:

=over

=item is

C<ro> (the default): the accessor reads, and dies when given a value.
C<rw>: given a value, it sets it and returns the object. C<lazy>:
read-only, the default built when first read.

=item default

A constant, or a code ref called with the object: by the constructor for
attributes not given, when first read for C<lazy> and C<rw> ones (a setter
may come first). Code defaults may read other attributes: one read before
the constructor got to it is built then.

=item required

The constructor dies without a defined value.

=item isa

A validator (see C<Sentry::Internal::Type>) the constructor applies to the
defined values given, keeping what it returns, e.g. a number for a
numeric string. Setters do not validate.

=back

Required and isa are checked by the constructor only: the accessors cost
no more than a hash lookup. For a method the class defines itself, C<has>
only declares the attribute (without default): the method is its
accessor. The constructor takes a list or a hash ref of attribute values.

=cut
