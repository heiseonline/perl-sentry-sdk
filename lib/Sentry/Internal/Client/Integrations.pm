package Sentry::Internal::Client::Integrations;
use Sentry::Internal::Base;

use Scalar::Util qw(blessed);
use Sentry::Internal::Integration ();
use Sentry::Integration::Base ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Process ();

# The integrations of a client, in the order of the options: the defaults,
# each replaced by a custom instance of the same class (that is how
# integrations are configured), the other custom ones and the one tracing
# functions_to_trace, without the disabled ones. A default whose module the
# application has not loaded is held as its class until it does (see
# Sentry::Internal::Integration->defer): its code is compiled only then.
sub from_options($class, $options) {
  my $custom = $options->integrations // [];
  my %disabled =
    map { ($_ => true) } ($options->disabled_integrations // [])->@*;
  my %custom_by_class = map { (ref $_ => $_) } $custom->@*;
  _warn_about_unknown_disabled(\%disabled, keys %custom_by_class);

  my @defaults = ($options->default_integrations // true)
    ? map {
      delete $custom_by_class{$_} // $_
    } Sentry::Internal::Integration->default_classes
    : ();

  my @tracing;
  if (my @functions = ($options->functions_to_trace // [])->@*) {
    require Sentry::Integration::FunctionsToTrace;
    @tracing = Sentry::Integration::FunctionsToTrace->new(
      functions => \@functions,
    );
  }

  my $self = $class->new(
    grep { !$disabled{ref $_ || $_} }
      @defaults,
      (grep { $custom_by_class{ref $_} } $custom->@*),
      @tracing,
  );
  $self->_instantiate_due;
  return $self;
}

# A misspelt class would leave the integration on without notice. Once per
# name and process, as unknown options: CGI applications initialize per
# request.
{
  my %warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    __PACKAGE__,
    sub { %warned = () },
  );

  sub _warn_about_unknown_disabled($disabled, @custom_classes) {
    my %known = map { ($_ => true) }
      Sentry::Internal::Integration->default_classes,
      'Sentry::Integration::FunctionsToTrace',
      @custom_classes;
    logger->warn(
      "Ignoring disabled integration $_: not an integration of the SDK or" .
        ' of the option integrations',
    ) for grep { !$known{$_} && !$warned{$_}++ } sort keys $disabled->%*;
    return;
  }
}

# @integrations: instances, and classes of default integrations to create
# once they are due
sub new($class, @integrations) {
  my $self = bless { _slots => \@integrations, _by_class => {} }, $class;
  $self->{_by_class}{ref $_} = $_ for grep { blessed $_ } @integrations;
  return $self;
}

sub all($self) {
  return grep { blessed $_ } $self->{_slots}->@*;
}

# Called on every instrumented call
sub get($self, $class) {
  return $self->{_by_class}{$class};
}

# The instance of $class, created now if it was waiting for its module
sub instance($self, $class) {
  my $slots = $self->{_slots};
  my ($index) =
    grep { !ref $slots->[$_] && $slots->[$_] eq $class } 0 .. $slots->$#*;
  return $self->get($class) if !defined $index;
  return undef if !Sentry::Internal::Integration->load($class)->is_ok;

  delete $self->{_overriding};
  return $self->{_by_class}{$class} = $slots->[$index] = $class->new;
}

# Creates the integrations due now, compiling their modules: before the
# client is in effect (see Sentry::Internal::Initializer)
sub prepare($self) {
  $self->_instantiate_due;
  return;
}

# Sets the integrations up for $client, in effect now: those due now, the
# others once their module is loaded
sub setup($self, $client) {
  $self->_instantiate_due;
  Sentry::Internal::Integration->setup([$self->all], $client);
  Sentry::Internal::Integration->defer($_, $client) for $self->_waiting;
  return;
}

sub _waiting($self) {
  return grep { !ref $_ } $self->{_slots}->@*;
}

sub _instantiate_due($self) {
  $self->instance($_)
    for grep { Sentry::Internal::Integration->is_due($_) } $self->_waiting;
  return;
}

# Those overriding $method of Sentry::Integration::Base: the others would
# do nothing. The option integrations does not require
# Sentry::Integration::Base.
sub overriding($self, $method) {
  return $self->{_overriding}{$method} //= do {
    my $as_is = Sentry::Integration::Base->can($method);
    [
      grep {
        my $own = $_->can($method);
        $own && $own != $as_is;
      } $self->all,
    ];
  };
}

# Those instrumenting something now, as the sdk metadata lists them
sub active($self) {
  return grep { !$_->can('is_active') || $_->is_active } $self->all;
}

# Why the SDK got no DSN, if an integration knows, e.g. that the server
# hides the environment
sub missing_dsn_hint($self) {
  my ($hint) = grep { defined } map { $_->missing_dsn_hint } $self->all;
  return $hint;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Integrations - Internal: the integrations a client uses

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Combines
the default integrations with the options C<integrations>,
C<default_integrations>, C<disabled_integrations> and
C<functions_to_trace> (see L<Sentry::SDK/"integrations">). A default
integration is loaded and created once the application loads a module it
instruments, also after C<init>; until then, it is not part of the list.

=head1 METHODS

=head2 from_options

  my $integrations = Sentry::Internal::Client::Integrations->from_options(
    $options,
  );

=head2 new

  my $integrations = Sentry::Internal::Client::Integrations->new(@instances);

=head2 all, get, instance

The instances, the one of a class, and the one of a default class, created
now if it was waiting.

=head2 prepare, setup

  $integrations->prepare;
  $integrations->setup($client);

C<prepare> creates the integrations due now, before C<init> puts the
client in effect; C<setup> installs and sets them up for the client in
effect, the waiting ones once their module is loaded (see
L<Sentry::Internal::Integration>). An integration whose setup dies is
turned off; the others are set up all the same.

=head2 overriding, active, missing_dsn_hint

Those overriding a method of L<Sentry::Integration::Base> (e.g.
C<process_event>), those instrumenting something, and why the SDK has no
DSN if an integration knows.

=cut
