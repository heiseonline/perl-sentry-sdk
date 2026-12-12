package Local::Spec;
use Sentry::Internal::Base;

use Carp qw(croak);
use Local::Hermetic;
use Scalar::Util qw(weaken);
use Test::More   ();

# The preamble of the spec tests and their runner, internal to them: RSpec's
# describe/it on top of Test::More, with what vitest adds. Each example
# (it) is a subtest named after it and the groups (describe) around it, run
# in the order of their definition. Hooks of a group:
#
#   before all/after all: once, around its examples
#   before each/after each: around each of its examples, also those of
#     nested groups; outer ones first before, last after
#   around: wraps an example with the group's before/after each hooks,
#     e.g. for `local`: around sub ($example) { local $x = 1; $example->() }
#   on_finish: registered by an example or a hook, runs after the example
#     and all its hooks (in before all: after the group), the last
#     registered first; how Local::Mock restores what it replaced
#
# An example that dies fails, as does one without assertions (an empty
# subtest) and one that warns: each warning not caught (warnings_of) is a
# failure. The after hooks of the groups whose before hooks ran run
# nevertheless, each of them. A group whose before all hook dies fails, its
# examples are not run.
#
# Options of an example or group, before its code:
#
#   it 'name' => { only => 1 } => sub {...}: runs only these examples of
#     the file (and those of groups marked so); fails where CI is true (as CI
#     services set it), so that it is not committed by accident
#   { skip => 'reason' }: reported as skipped, hooks not run
#   { todo => 'reason' }: failures do not fail the test; without code a
#     reminder of an example to write
#
# SPEC_FILTER=regex runs only the examples whose full name matches.

use constant _EXPORTS => qw(describe context it they it_each before after
  around on_finish runtests dies lives warnings_of);

use constant _OPTIONS => { only => 1, skip => 1, todo => 1 };

my $Root = _group('');
our $Current;     # the group being defined
our $Finally;     # the on_finish code of the running example or group
our $Warnings;    # the warnings the running example did not catch

# Of the examples todo: Test::Builder takes $TODO from the package calling
# it
our $TODO;

# Warnings outside examples fail too, but not those of processes forked by
# the test nor at exit, when there is no test left to fail
my $Pid = $$;
my $Done;

# Test::More exports to the package calling its import, hence the eval in
# the test's package; the pragmas reach the test's code as it is still
# compiling
sub import ($class) {
  my $target = caller;
  eval "package $target; Test::More->import; 1"    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    or die $@;
  no strict 'refs';
  *{"${target}::$_"} = \&{$_} for _EXPORTS;
  Sentry::Internal::Base->import;
  $SIG{__WARN__} = \&_unexpected_warning;
  return;
}

sub _unexpected_warning ($warning) {
  return warn $warning if $$ != $Pid || $Done;
  return push $Warnings->@*, $warning if $Warnings;
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return _fail('no warning outside examples', $warning);
}

# Freed with the tree after the run, and the closures with it, as are the
# objects they hold (e.g. servers stopping in DESTROY)
sub _child ($node, $group) {
  weaken($node->{parent} = $group);
  return $node;
}

sub _group ($name, $options = {}) {
  return {
    name     => $name,
    options  => $options,
    children => [],         # groups and examples, as defined
    map { $_ => [] } qw(before_all before_each after_each after_all around),
  };
}

# (name, options, code), the options optional
sub _definition ($what, $name, @rest) {
  my $options = ref $rest[0] eq 'HASH' ? shift @rest : {};
  my ($code)  = @rest;
  my @unknown = grep { !_OPTIONS->{$_} } sort keys %$options;
  croak "$what '$name': unknown options @unknown" if @unknown;
  croak qq{"$name" needs a code reference}
    if ref $code ne 'CODE' && !($what eq 'it' && defined $options->{todo});
  return ($options, $code);
}

sub describe ($name, @rest) {
  croak 'describe needs a name and a code reference' if ref $rest[-1] ne 'CODE';
  my ($options, $code) = _definition(describe => $name, @rest);
  my $parent = $Current // $Root;
  my $group  = _child(_group($name, $options), $parent);
  push $parent->{children}->@*, $group;
  local $Current = $group;
  $code->();
  return;
}

sub context { goto &describe }

sub it ($name, @rest) {
  my ($options, $code) = _definition(it => $name, @rest);
  my $group = $Current // $Root;
  push $group->{children}->@*,
    _child(
      {
        name    => $name,
        code    => $code,
        options => $options,
        defined => _definer(),
      },
      $group
    );
  return;
}

# Where the test defined the example, for its failures: Test::Builder
# reports the runner's lines
sub _definer () {
  my $level = 0;
  $level++ while (caller $level)[0] eq __PACKAGE__;
  my (undef, $file, $line) = caller $level;
  return "$file line $line";
}

sub they { goto &it }

# One example per row: the name is a format, filled with the row's values
# (sprintf for an array, {key} for a hash), the code gets the row's values
# (a hash as a whole)
sub it_each ($name, @rest) {
  my $code = pop @rest;
  my $rows = pop @rest;
  croak 'it_each needs a name, rows and a code reference'
    if ref $rows ne 'ARRAY' || ref $code ne 'CODE';
  for my $row (@$rows) {
    my @args = ref $row eq 'ARRAY' ? @$row : ($row);
    my $title
      = ref $row eq 'HASH'
      ? $name =~ s/\{(\w+)\}/$row->{$1} \/\/ 'undef'/ger
      : do { no warnings 'redundant'; sprintf $name, @args };
    it($title, @rest, sub { $code->(@args) });
  }
  return;
}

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

sub on_finish : prototype(&) ($code) {
  croak 'on_finish belongs in an example or a hook' if !$Finally;
  push $Finally->@*, $code;
  return;
}

# The error the code died with, or undef
sub dies : prototype(&) ($code) {
  local $@;
  return eval { $code->(); 1 } ? undef : $@;
}

# Whether the code returned; the error as diagnostics if not
sub lives : prototype(&) ($code) {
  my $error = &dies($code) // return !!1;
  Test::More::diag("died: $error");
  return !!0;
}

# The warnings the code gave, which thus fail no test
sub warnings_of : prototype(&) ($code) {
  my @warnings;
  local $SIG{__WARN__} = sub ($warning) { push @warnings, $warning };
  $code->();
  return \@warnings;
}

sub runtests () {
  croak 'runtests belongs at the end of the file, outside describe' if $Current;
  my $root = $Root;
  $Root = _group('');
  my $only   = _only($root);
  my $filter = $ENV{SPEC_FILTER};
  $filter = eval {qr/$filter/} // croak "SPEC_FILTER is no regex: $@"
    if defined $filter;
  my %run = (filter => $filter, only => $only);
  _select($root, %run);
  return _done() if !_has_examples($root);

  _run_group($root);
  return _done();
}

# Whether an example or group of the tree is marked only, where it may be
sub _only ($root) {
  my @marked = _marked($root);
  return !!0 if !@marked;
  return !!1 if !$ENV{CI};
  _fail('only is for development, not for CI',
    join "\n", map { _full_name($_) } @marked);
  return !!0;
}

sub _marked ($node) {
  return ($node->{options}{only} ? $node : ()),
    map { _marked($_) } ($node->{children} // [])->@*;
}

# Marks the examples to run; those left out by only are reported skipped,
# those left out by the filter not at all
sub _select ($group, %run) {
  $run{only} = !!0 if $group->{options}{only};
  for my $child ($group->{children}->@*) {
    if (!_is_example($child)) {
      _select($child, %run);
      next;
    }
    $child->{selected}
      = !defined $run{filter} || _full_name($child) =~ $run{filter};
    $child->{options}{skip} //= 'not marked only'
      if $run{only} && !$child->{options}{only};
  }
  return;
}

sub _done () {
  my $builder = Test::More->builder;
  $builder->plan(skip_all => "SPEC_FILTER '$ENV{SPEC_FILTER}' matches nothing")
    if !$builder->current_test && defined $ENV{SPEC_FILTER};
  $Done = !!1;
  return Test::More::done_testing();    # true, as `do FILE` expects
}

sub _is_example ($node) { !exists $node->{children} }

sub _has_examples ($group) {
  return !!grep { _is_example($_) ? $_->{selected} : _has_examples($_) }
    $group->{children}->@*;
}

# Whether the group has an example to run, not only to report as skipped
# or todo: its hooks run only then
sub _has_runnable ($group) {
  return !!0 if $group->{options}{skip};
  return !!grep {
    _is_example($_)
      ? $_->{selected} && !$_->{options}{skip} && $_->{code}
      : _has_runnable($_)
  } $group->{children}->@*;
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
  return _skip_group($group, $group->{options}{skip})
    if $group->{options}{skip};
  if (!_has_runnable($group)) {
    _is_example($_) ? _run_example($_) : _run_group($_)
      for $group->{children}->@*;
    return;
  }

  local $Finally = [];
  my $todo = _todo($group);
  local $TODO = defined $todo ? _reason($todo, q{todo}) : undef;
  my $name = _full_name($group);
  if (_before_all($name, $group->{before_all}->@*)) {
    for my $child ($group->{children}->@*) {
      _is_example($child) ? _run_example($child) : _run_group($child);
    }
    for my $after ($group->{after_all}->@*) {
      my $error = _try($after) // next;
      _fail("$name (after all)", $error);
    }
  }
  _fail("$name (on_finish)", $_) for _finish();
  return;
}

# Runs the hooks up to the first that dies; returns whether none did
sub _before_all ($name, @hooks) {
  for my $hook (@hooks) {
    my $error = _try($hook) // next;
    _fail("$name (before all)", $error);
    return !!0;
  }
  return !!1;
}

sub _skip_group ($group, $reason) {
  for my $child ($group->{children}->@*) {
    if (!_is_example($child)) {
      _skip_group($child, $reason);
    } elsif ($child->{selected}) {
      _skip($child, $reason);
    }
  }
  return;
}

# With the name: Test::Builder's skip leaves it out
sub _skip ($example, $reason) {
  Test::More->builder->skip(
    _full_name($example) . ': ' . _reason($reason, q{skipped}));
  return;
}

sub _run_example ($example) {
  return if !$example->{selected};
  my $name    = _full_name($example);
  my $options = $example->{options};
  my $todo    = _todo($example);
  my $builder = Test::More->builder;
  return _skip($example, $options->{skip}) if $options->{skip};
  return $builder->todo_skip("$name: " . _reason($todo, q{todo}))
    if !$example->{code};

  my @lineage = _lineage($example);
  local $TODO                 = defined $todo ? _reason($todo, q{todo}) : undef;
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  Test::More::subtest(
    $name => sub {
      local $TODO;    # its assertions fail, the subtest is todo
      local $Warnings = [];
      local $Finally  = [];
      my @errors
        = grep {defined} _try(sub { _wrapped($example->{code}, @lineage) }),
        _finish();
      _fail('lives',       join "\n", @errors)       if @errors;
      _fail('no warnings', join '',   $Warnings->@*) if $Warnings->@*;
      Test::More::diag("The example is defined at $example->{defined}.")
        if !Test::More->builder->is_passing;
    }
  );
  return;
}

# Its own, or the one of the innermost group that has one
sub _todo ($example) {
  for my $node ($example, reverse _lineage($example)) {
    return $node->{options}{todo} if defined $node->{options}{todo};
  }
  return undef;
}

sub _reason ($option, $default) {
  return $option =~ /\A1?\z/ ? $default : $option;
}

# For the tests of what registers on_finish code (Local::Mock): runs $code
# with on_finish of its own, run at its end, and dies with their errors.
# The example sees afterwards what the next one would.
sub finishing ($code) {
  local $Finally = [];
  $code->();
  my @errors = _finish();
  die @errors if @errors;
  return;
}

# Runs the on_finish code registered, the last first, each of it; returns
# the errors
sub _finish () {
  my @errors;
  while (my $code = pop $Finally->@*) {
    push @errors, _try($code) // ();
  }
  return @errors;
}

# Runs $code within the hooks of the groups, the outermost first
sub _wrapped ($code, $group = undef, @inner) {
  return $code->() if !$group;

  # A before each hook that dies skips the after each hooks of its group,
  # not those of the outer groups
  my $run = sub {
    $_->() for $group->{before_each}->@*;
    my @errors = grep {defined} _try(sub { _wrapped($code, @inner) }),
      map { _try($_) } $group->{after_each}->@*;
    die join "\n", @errors if @errors;
  };
  for my $around (reverse $group->{around}->@*) {
    my $inner = $run;
    $run = sub {
      my ($ran, $error);

      # An around catching the example's error must not hide it
      $around->(sub {
        $ran   = 1;
        $error = _try($inner);
        die $error if defined $error;
      });
      croak 'around did not run the example' if !$ran;
      die $error                             if defined $error;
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
