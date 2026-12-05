package Sentry::Base;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)

use Carp      qw(croak);
use mro       ();
use Sub::Util qw(set_subname);

# Only what the SDK uses; a bundle like ':5.16' would bring `switch`, which
# is deprecated. unicode_strings: string operations independent of the
# internal encoding.
use constant _FEATURES => qw(signatures state unicode_strings);

# The SDK must not dictate the application's version of an object system, so
# its classes get by with this: a constructor and accessors with defaults.
# Attributes are hash entries, so moving to perl's `class` feature later
# only changes the declarations.

sub import ($class, $base = undef) {

  # Not for `use` of the classes inheriting it
  return if $class ne __PACKAGE__;

  my $caller = caller;

  if (defined $base) {
    $base = __PACKAGE__ if $base eq '-base';
    require(($base =~ s{::}{/}gr) . '.pm') unless $base->can('new');

    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    push @{"${caller}::ISA"}, $base;
    *{"${caller}::has"} = set_subname("${caller}::has",
      sub ($names, $default = undef) { _attr($caller, $names, $default) });
  }

  strict->import;
  warnings->import;
  feature->import(_FEATURES);
  warnings->unimport('experimental::signatures');
  return;
}

# For packages whose subroutines wrap the application's calls: Carp skips
# their frames, so carp and croak report the application's code as without
# the SDK. Full stack traces (confess) still show them.
sub hide_from_carp ($package) {
  ## no critic (Variables::ProhibitPackageVars)
  $Carp::Internal{$package}++;
  return;
}

sub new ($class, @args) {
  return bless { @args == 1 ? $args[0]->%* : @args }, ref $class || $class;
}

# class => { name of an attribute declared with has => 'generated' or
# 'own' (accessor) }
my %Attributes;

# The attributes a class and its ancestors declared with `has`: what its
# constructor may be given (methods are no attributes)
sub attributes ($class) {
  my %names;
  for my $ancestor (mro::get_linear_isa($class)->@*) {
    @names{ keys(($Attributes{$ancestor} // {})->%*) } = ();
  }
  my @sorted = sort keys %names;
  return @sorted;
}

sub _defines ($class, $name) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return defined &{"${class}::$name"};
}

sub _attr ($class, $names, $default) {
  croak 'Default has to be a code reference or constant value'
    if ref $default && ref $default ne 'CODE';

  for my $name (ref $names ? $names->@* : $names) {
    croak qq{Attribute "$name" invalid} unless $name =~ /\A[a-zA-Z_]\w*\z/;

    # A method of that name the class wrote itself is the accessor: `has`
    # only declares the attribute then
    my $declared = $Attributes{$class}{$name} // '';
    if ($declared eq 'own' || (!$declared && _defines($class, $name))) {
      croak
        qq{Attribute "$name" has an accessor of its own, it takes no default}
        if defined $default;
      $Attributes{$class}{$name} = 'own';
      next;
    }

    my $accessor = sub ($self, @value) {
      if (@value) {
        $self->{$name} = $value[0];
        return $self;
      }
      return $self->{$name} if exists $self->{$name} || !defined $default;
      return $self->{$name} = ref $default ? $default->($self) : $default;
    };

    $Attributes{$class}{$name} = 'generated';
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    *{"${class}::$name"} = set_subname("${class}::$name", $accessor);
  }
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Base - Internal: base class and pragmas of the SDK's modules

=head1 SYNOPSIS

  package Sentry::Foo;
  use Sentry::Base -base;    # or: use Sentry::Base 'Sentry::Parent';

  has name  => 'default';
  has items => sub ($self) { [] };    # lazy, built on first use

  # Just strict, warnings and signatures
  package Sentry::Bar;
  use Sentry::Base;

=head1 DESCRIPTION

Internal. Enables C<strict>, C<warnings> and the features C<signatures>
(without the experimental warning of perls before 5.36), C<state> and
C<unicode_strings> and, with C<-base> or a base class, makes the caller a class with a constructor and C<has>.

C<Sentry::Base::attributes($class)> returns the names of the attributes
the class and its ancestors declared with C<has>, sorted.

C<hide_from_carp($package)> makes L<Carp> skip the frames of a package
whose subroutines wrap calls of the application.

C<has> creates accessors: without argument they return the value, with one
they set it and return the object. For a method the class defines itself,
C<has> only declares the attribute (without default): the method is its
accessor. A default is a constant or a code ref,
which is called with the object the first time the value is read. The
constructor takes a list or a hash ref of attribute values.

=cut
