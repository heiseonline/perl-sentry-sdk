package Sentry::Integration::FunctionsToTrace;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::CallContext    ();
use Sentry::Internal::Logger         qw(logger);
use Sentry::Internal::Phases         ();
use Sentry::Internal::Process        ();

# The function specs of the option functions_to_trace, validated by
# Sentry::Options: { qualified_name => 'Pkg::sub', op => ..., description => ... },
# keys not given undef
has functions => (is => 'lazy', default => sub { [] });

has _by_name => (
  is      => 'lazy',
  default => sub ($self) {
    +{ map { ($_->{qualified_name} => $_) } $self->functions->@* };
  }
);

# The application's own code. Spec: telemetry/traces/trace-origin/
sub origin ($self) {'manual'}

sub setup_once ($self) {
  return;
}

# Functions waiting for their module: one callback each, however often
# init runs (CGI applications initialize per request)
my %Pending;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  'Sentry::Integration::FunctionsToTrace: waiting for modules',
  sub { %Pending = () }
);

# Per client: a later init may name further functions. Each is wrapped once
# per process; the wrapper asks the current client whether to trace it.
sub setup ($self, $client) {
  for my $name (sort keys $self->_by_name->%*) {
    my ($package, $function) = $name =~ /\A(.+)::(\w+)\z/;

    # Packages of the script itself or of another module's file never show
    # up in %INC under their name: they count as loaded once they have
    # functions
    if (_has_functions($package)) {
      $self->_wrap($package, $function);
    } elsif (!$Pending{$name}++) {
      Sentry::Instrumentation::Patcher::when_loaded(
        $package,
        sub {
          delete $Pending{$name};
          $self->_wrap($package, $function);
        }
      );
    }
  }
  return;
}

sub _has_functions ($package) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return grep { _is_defined("${package}::$_") } keys %{"${package}::"};
}

sub _is_defined ($name) {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  return defined &{$name};
}

# Names that are no function, warned about once per process
my %Missing;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_WARNINGS,
  'Sentry::Integration::FunctionsToTrace: missing ones warned about',
  sub { %Missing = () }
);

sub _wrap ($self, $package, $function) {
  my $name = "${package}::$function";
  if (!_is_defined($name)) {
    logger->warn("functions_to_trace: $name is no function")
      if !$Missing{$name}++;
    return;
  }

  my $phases = Sentry::Internal::Phases->new(
    __PACKAGE__,
    __PACKAGE__ . " $name",
    {
      before => sub ($integration, $context, @) {
        _start($integration, $context, $name);
      },
      finally => \&_end,
    }
  );
  Sentry::Instrumentation::Patcher::around(
    $package, $function,
    # Not by patch: functions are wrapped whenever init names them, not
    # once per process. The arguments stay aliased to the caller's, which
    # functions may change ($_[0] =~ s/...//).
    $phases->resolving_wrapper(sub {
      my $context     = Sentry::Internal::CallContext->current;
      my $integration = $context->integration(__PACKAGE__) or return;
      return ($integration, $context);
    }),
    __PACKAGE__
  );
  $self->activate;
  return;
}

# The span is the active one during the call, so that spans of what the
# function calls (queries, requests, other traced functions) nest in it
sub _start ($self, $context, $name) {
  my $spec            = $self->_by_name->{$name} or return;
  my $instrumentation = $self->instrumentation($context);
  my $parent          = $instrumentation->parent_span or return;
  return {
    instrumentation => $instrumentation,
    span            => $instrumentation->start_active_child_span(
      $parent,
      {
        op          => $spec->{op}          // 'function',
        description => $spec->{description} // $spec->{qualified_name},
      }
    ),
  };
}

sub _end ($self, $context, $state, $outcome) {
  $state->{instrumentation}->end_span($state->{span}, $outcome);
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::FunctionsToTrace - Spans for the functions of the option functions_to_trace

=head1 DESCRIPTION

Records a span for every call of the functions named by
L<Sentry::SDK/"functions_to_trace"> while a span is active. The SDK adds it
when the option is set; it needs no configuration of its own.

A function is wrapped at L<Sentry::SDK/"init"> if it is defined then,
otherwise once its package is loaded as a module (C<My::Module::run> once
C<My/Module.pm> is loaded). Calls outside of spans cost one lookup.

Not traced are therefore:

=over

=item * functions of a package defined after C<init> in a file of another
name (e.g. C<My::Helpers> in F<My/App.pm>, loaded after C<init>): load the
file before calling C<init>;

=item * calls through code references taken before C<init> (e.g.
C<< \&My::Jobs::run >> stored in a dispatch table, or a callback
registered with a framework): call C<init> before such code runs, e.g. at
the top of the script or the startup file.

=back

The span (op C<function> unless given, named after the C<description>
given or the qualified name, origin C<manual>) is the active span during the call, so that the spans of
what the function does nest in it.

=head1 ATTRIBUTES

=head2 functions

The function specs of the option.

=head1 METHODS

=head2 setup

Wraps the functions not wrapped yet, for every client.

=head2 setup_once, origin

See L<Sentry::Integration::Base>.

=cut
