package Local::Spec;
use Sentry::Base;

use Carp qw(croak);
use Local::Hermetic;
use Scalar::Util qw(weaken);
use Test::More   ();

# The preamble of the spec tests and their runner, internal to them: RSpec's
# describe/it on top of Test::More. Each example (it) is a subtest named
# after it and the groups (describe) around it, run in the order of their
# definition. Hooks of a group:
#
#   before all/after all: once, around its examples
#   before each/after each: around each of its examples, also those of
#     nested groups; outer ones first before, last after
#   around: wraps an example with the group's before/after each hooks,
#     e.g. for `local`: around sub ($example) { local $x = 1; $example->() }
#
# An example that dies fails, as does one without assertions (an empty
# subtest); the after hooks of the groups whose before hooks ran run
# nevertheless, each of them. A group whose before all hook dies fails, its
# examples are not run.

use constant _EXPORTS =>
  qw(describe context it they before after around runtests);

my $Root = _group('');
our $Current;    # the group being defined

# Test::More exports to the package calling its import, hence the eval in
# the test's package; the pragmas reach the test's code as it is still
# compiling
sub import ($class) {
  my $target = caller;
  eval "package $target; Test::More->import; 1"    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    or die $@;
  no strict 'refs';
  *{"${target}::$_"} = \&{$_} for _EXPORTS;
  Sentry::Base->import;
  return;
}

# Freed with the tree after the run, and the closures with it, as are the
# objects they hold (e.g. servers stopping in DESTROY)
sub _child ($node, $group) {
  weaken($node->{parent} = $group);
  return $node;
}

sub _group ($name) {
  return {
    name     => $name,
    children => [],      # groups and examples, as defined
    map { $_ => [] } qw(before_all before_each after_each after_all around),
  };
}

sub describe ($name, $code = undef) {
  croak 'describe needs a name and a code reference' if ref $code ne 'CODE';
  my $parent = $Current // $Root;
  my $group  = _child(_group($name), $parent);
  push $parent->{children}->@*, $group;
  local $Current = $group;
  $code->();
  return;
}

sub context { goto &describe }

sub it ($name, $code = undef) {
  croak qq{"$name" needs a code reference} if ref $code ne 'CODE';
  my $group = $Current // $Root;
  push $group->{children}->@*, _child({ name => $name, code => $code }, $group);
  return;
}

sub they { goto &it }

sub before ($type, $code = undef) { _hook(before => $type, $code) }
sub after  ($type, $code = undef) { _hook(after  => $type, $code) }

sub _hook ($when, $type, $code) {
  ($type, $code) = (each => $type) if !defined $code;
  croak "$when needs 'each' or 'all' and a code reference"
    if ($type ne 'each' && $type ne 'all') || ref $code ne 'CODE';
  push(($Current // $Root)->{"${when}_$type"}->@*, $code);
  return;
}

sub around : prototype(&) ($code) {
  push(($Current // $Root)->{around}->@*, $code);
  return;
}

sub runtests () {
  croak 'runtests belongs at the end of the file, outside describe' if $Current;
  my $root = $Root;
  $Root = _group('');
  _run_group($root);
  return Test::More::done_testing();    # true, as `do FILE` expects
}

sub _is_example ($node) { !exists $node->{children} }

sub _has_examples ($group) {
  return !!grep { _is_example($_) || _has_examples($_) } $group->{children}->@*;
}

# The groups from the outermost to $node's own
sub _lineage ($node) {
  my @lineage;
  for (my $group = $node->{parent}; $group; $group = $group->{parent}) {
    unshift @lineage, $group;
  }
  return @lineage;
}

sub _full_name ($node) {
  my $name = join ' ', map { $_->{name} } _lineage($node), $node;
  return $name =~ s/\s+/ /gr =~ s/\A //r =~ s/ \z//r;
}

sub _run_group ($group) {
  return if !_has_examples($group);

  for my $before ($group->{before_all}->@*) {
    my $error = _try($before) // next;
    return _fail(_full_name($group) . ' (before all)', $error);
  }
  for my $child ($group->{children}->@*) {
    _is_example($child) ? _run_example($child) : _run_group($child);
  }
  for my $after ($group->{after_all}->@*) {
    my $error = _try($after) // next;
    _fail(_full_name($group) . ' (after all)', $error);
  }
  return;
}

sub _run_example ($example) {
  my @lineage = _lineage($example);
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  Test::More::subtest(
    _full_name($example) => sub {
      my $error = _try(sub { _wrapped($example->{code}, @lineage) });
      _fail('lives', $error) if defined $error;
    }
  );
  return;
}

# Runs $code within the hooks of the groups, the outermost first
sub _wrapped ($code, $group = undef, @inner) {
  return $code->() if !$group;

  my $run = sub {
    $_->() for $group->{before_each}->@*;
    my @errors = grep {defined} _try(sub { _wrapped($code, @inner) }),
      map { _try($_) } $group->{after_each}->@*;
    die join "\n", @errors if @errors;
  };
  for my $around (reverse $group->{around}->@*) {
    my $inner = $run;
    $run = sub {
      my $ran;
      $around->(sub { $ran = 1; $inner->() });
      croak 'around did not run the example' if !$ran;
    };
  }
  $run->();
  return;
}

# Runs $code; returns its error if it died
sub _try ($code) {
  local $@;
  return undef if eval { $code->(); 1 };
  return $@ eq '' ? 'died' : $@;
}

sub _fail ($name, $error) {
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  Test::More::fail($name);
  Test::More::diag($error);
  return;
}

1;
