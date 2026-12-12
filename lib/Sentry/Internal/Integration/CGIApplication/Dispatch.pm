package Sentry::Internal::Integration::CGIApplication::Dispatch;
use Sentry::Internal::Base;

use Sentry::Instrumentation          qw(guarded);
use Sentry::Instrumentation::Local   qw(local_elements);
use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Phases         ();
use Sentry::Internal::Route          qw(route_of_pattern);
use Sentry::Internal::Process        ();

# CGI::Application::Dispatch does not tell which rule of its table matched.
# _parse_path, which subclasses override with a syntax of their own (as
# CGI::Application::Dispatch::Regexp does), returns the arguments of the
# first rule that matches: asked rule by rule, it tells the rule as well.
# The rule a dispatcher matched last is the route of the application its
# _run_app runs; per dispatcher, as a dispatch may fail in between (e.g. a
# module that does not load) and a subclass may not ask the wrapped code.

# matched_by: dispatcher (class) => route; running: the route of the
# application being dispatched to; dispatching: the depth of its run (see
# run_depth of the integration), as dispatchers may run in run modes
my %Route = (matched_by => {});

# The integration installing this
my $Owner;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__, sub { %Route = (matched_by => {}) });

sub route ($class) { return $Route{running} }

# Whether the run at that depth is one a dispatcher runs
sub dispatched ($class, $run) { return ($Route{dispatching} // 0) == $run }

# Only the methods a package defines itself: wrapping inherited ones would
# wrap the parent's code twice. Each makes the wrapper of its package, once
# installed.
my $path_rule = sub ($) { _parse_path_by_rule(\&_route_of_path_rule) };
my %Wrappers  = (
  'CGI::Application::Dispatch' =>
    { _parse_path => $path_rule, _run_app => \&_running_app },
  'CGI::Application::Dispatch::PSGI' =>
    { _parse_path => $path_rule, _run_app => \&_running_app },
  'CGI::Application::Dispatch::Regexp' =>
    { _parse_path => sub ($) { _parse_path_by_rule(\&route_of_pattern) } },
);

sub install ($class, $owner) {
  $Owner = $owner;
  for my $package (sort keys %Wrappers) {
    my $wrappers = $Wrappers{$package};
    Sentry::Instrumentation::Patcher::when_loaded(
      $package => sub {
        Sentry::Instrumentation::Patcher::around($package, $_,
          $wrappers->{$_}->($package), $owner)
          for sort keys $wrappers->%*;
      }
    );
  }
  return;
}

sub _dispatcher ($self) { return ref $self || $self }

# Not phased: it calls the original once per rule. The SDK's own code
# there, naming the rule, is guarded.
sub _parse_path_by_rule ($route_of_rule) {
  return sub ($orig, $self, $path, $table, @rest) {
    delete $Route{matched_by}{ _dispatcher($self) };
    return $orig->($self, $path, $table, @rest) if ref $table ne 'ARRAY';
    for my $i (grep { $_ % 2 == 0 } keys $table->@*) {
      my $rule  = $table->[$i];
      my $match = $orig->($self, $path, [$rule, $table->[$i + 1]], @rest)
        or next;
      $Route{matched_by}{ _dispatcher($self) }
        = guarded(sub { $route_of_rule->($rule) });
      return $match;
    }
    return;
  };
}

# Whatever the client: the route belongs to the application's run, which
# CGI::Application's integration records as soon as there is one. The
# phases run without integration and context.
sub _running_app ($package) {
  my $phases = Sentry::Internal::Phases->new(
    $Owner,
    "$Owner ${package}::_run_app",
    {
      before => sub ($, $, $self, @) {
        return local_elements(
          \%Route,
          running     => delete $Route{matched_by}{ _dispatcher($self) },
          dispatching => $Owner->run_depth + 1,
        );
      },
    }
  );
  return $phases->wrapper;
}

# Without the HTTP method a rule may be restricted to ("[post]"), with the
# leading slash dispatch adds
sub _route_of_path_rule ($rule) {
  $rule =~ s/\[[^\]]+\]\z//;
  return $rule =~ m{\A/} ? $rule : "/$rule";
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::CGIApplication::Dispatch - Internal: the route CGI::Application::Dispatch matched

=head1 DESCRIPTION

Internal to L<Sentry::Integration::CGIApplication>; not part of the public
API, may change without notice.

=head1 METHODS

=head2 install

=head2 dispatched

=head2 route

=cut
