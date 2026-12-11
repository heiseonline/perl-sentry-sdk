package Sentry::Internal::Integration::CGIApplication::Dispatch;
use Sentry::Internal::Base;

use re                               qw(regexp_pattern);
use Sentry::Instrumentation::Patcher ();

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

sub route ($class) { return $Route{running} }

# Whether the run at that depth is one a dispatcher runs
sub dispatched ($class, $run) { return ($Route{dispatching} // 0) == $run }

# Only the methods a package defines itself: wrapping inherited ones would
# wrap the parent's code twice
my %Wrappers = (
  'CGI::Application::Dispatch' => {
    _parse_path => _parse_path_by_rule(\&_route_of_path_rule),
    _run_app    => \&_run_app,
  },
  'CGI::Application::Dispatch::PSGI' => {
    _parse_path => _parse_path_by_rule(\&_route_of_path_rule),
    _run_app    => \&_run_app,
  },
  'CGI::Application::Dispatch::Regexp' =>
    { _parse_path => _parse_path_by_rule(\&_route_of_regexp_rule) },
);

sub install ($class, $owner) {
  $Owner = $owner;
  for my $package (sort keys %Wrappers) {
    my $wrappers = $Wrappers{$package};
    Sentry::Instrumentation::Patcher::when_loaded(
      $package => sub {
        Sentry::Instrumentation::Patcher::around($package, $_,
          $wrappers->{$_}, $owner)
          for sort keys $wrappers->%*;
      }
    );
  }
  return;
}

sub _dispatcher ($self) { return ref $self || $self }

sub _parse_path_by_rule ($route_of_rule) {
  return sub ($orig, $self, $path, $table, @rest) {
    delete $Route{matched_by}{ _dispatcher($self) };
    return $orig->($self, $path, $table, @rest) if ref $table ne 'ARRAY';
    for my $i (grep { $_ % 2 == 0 } keys $table->@*) {
      my $rule  = $table->[$i];
      my $match = $orig->($self, $path, [$rule, $table->[$i + 1]], @rest)
        or next;
      $Route{matched_by}{ _dispatcher($self) } = $route_of_rule->($rule);
      return $match;
    }
    return;
  };
}

sub _run_app ($orig, $self, @args) {
  ## no critic (Variables::ProhibitLocalVars)
  local $Route{running}     = delete $Route{matched_by}{ _dispatcher($self) };
  local $Route{dispatching} = $Owner->run_depth + 1;
  return $orig->($self, @args);
}

# Without the HTTP method a rule may be restricted to ("[post]"), with the
# leading slash dispatch adds
sub _route_of_path_rule ($rule) {
  $rule =~ s/\[[^\]]+\]\z//;
  return $rule =~ m{\A/} ? $rule : "/$rule";
}

# A rule by its pattern. Without anchors, which Dispatch::Regexp adds
# anyway, and without the flags perl writes around qr// interpolated into
# a rule ("(?^u:...)"): they only clutter the name.
sub _route_of_regexp_rule ($rule) {
  my $pattern   = (regexp_pattern($rule))[0] // "$rule";
  my $unescaped = qr/(?<!\\)((?:\\\\)*)/;
  $pattern =~ s/$unescaped\(\?\^[a-z]*:/$1(?:/g;
  $pattern =~ s/\A(?:\^|\\A)//;
  $pattern =~ s/$unescaped(?:\$|\\[zZ])\z/$1/;
  return $pattern;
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
