package Sentry::Internal::Stacktrace::LocalVariables;
use Sentry::Internal::Base -base;

use B                                    ();
use List::Util                           qw(min);
use overload                             ();
use PadWalker                            ();
use Scalar::Util                         qw(blessed looks_like_number weaken);
use Sentry::Internal::Clock              ();
use Sentry::Internal::Logger             qw(logger);
use Sentry::Internal::Normalizer         ();
use Sentry::Internal::Stacktrace         ();
use Sentry::Internal::Stacktrace::Origin ();
use Sentry::Internal::Try                qw(try_catch);
use Sentry::Internal::Text               qw(truncate);

# The values of the lexical variables of the frames of a stack, as Sentry's
# frame vars. Perl unwinds the frames of an exception before anything can
# capture it, so they are taken where it is thrown: by the die handler, at
# every die, also of exceptions caught right away. That must be cheap: the
# frames of the application only, values three levels deep within a budget
# of values per frame, and none at all beyond 200 throws a second (a loop
# catching its own exceptions). A deep recursion gets them for its
# innermost frames, within a budget of text per stack, so that the event
# stays within the size Sentry accepts. The stacks sent per second are
# limited too, counted when an event takes them, so that exceptions caught
# by the application do not use up what reported ones may send. Stacks of the place an event is captured at
# (messages with attach_stacktrace, exceptions thrown nowhere the die
# handler saw) are taken there.
#
# The values are copied at once. References to the variables would keep
# objects alive (and their destructors, e.g. releasing locks, from running)
# as long as the exception is remembered. Objects are their string; only
# their own stringification is called (see Sentry::Internal::Normalizer).
use constant {
  _MAX_FRAMES            => 50,
  _MAX_TEXT              => 100_000,
  _NUMBER_LENGTH         => 16,
  _MAX_SENT_PER_SECOND   => 50,
  _MAX_THROWS_PER_SECOND => 200,
  _MAX_DEPTH             => 3,
  _MAX_NESTED_VALUES     => 50,
  _MAX_BREADTH           => 10,
  _MAX_VALUE_LENGTH      => 1024,
  _MAX_SORTED_KEYS       => 256,
  _MAX_REMEMBERED_CODE   => 1000,
};

# Text rather than a number, as the JSON encoders tell them: builtin's test
# is cheap, perls before 5.36 lack it. Its calls are experimental.
BEGIN {
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  *_is_text
    = defined &{'builtin::created_as_string'}
    ? \&{'builtin::created_as_string'}
    : sub ($value) { !!(B::svref_2object(\$value)->FLAGS & B::SVp_POK) };
}
no warnings 'experimental';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)

# What a frame's package and file tell
use constant { _SDK => 0, _HELPER => 1, _LIB => 2, _IN_APP => 3 };

has origin => sub { Sentry::Internal::Stacktrace::Origin->new };

# Variables not taken of the code of a package: package => { name => 1 },
# see hide_variables
my %Hidden;

# For integrations: variables of code in $package that are not worth their
# cost, e.g. the output a template engine has rendered so far
sub hide_variables ($class, $package, @names) {
  $Hidden{$package}{$_} = 1 for @names;
  return;
}

# The variables of $frames, the current stack in caller() layout (see
# Sentry::Internal::Stacktrace->from_caller) seen from a caller of this, where an
# exception is thrown: [[file, line, {name => value}], ...], innermost
# first, for the frames chosen. Undef if this cannot tell or the SDK threw
# it: its own exceptions, e.g. of optional modules it tries to load, have
# none, and once too many were thrown lately. Not counted for events: see
# admit.
sub capture ($self, $frames) {
  return undef if $self->_counts_over('_thrown', _MAX_THROWS_PER_SECOND);
  return $self->_guarded_capture($frames, skip_sdk_callers => !!0);
}

# Like capture, for $frames of the place where the SDK was called to capture
# an event: from the application's call on, the SDK's frames leading there
# are no throw of its own. Counted, as the event takes them.
sub capture_from_caller ($self, $frames) {
  return undef if $self->_counts_over('_sent', _MAX_SENT_PER_SECOND);
  return $self->_guarded_capture($frames, skip_sdk_callers => !!1);
}

# The variables taken at a throw, for an event: undef once too many were
# sent lately
sub admit ($self, $variables) {
  return undef
    if !$variables || $self->_counts_over('_sent', _MAX_SENT_PER_SECOND);
  return $variables;
}

# An optional extra: failing, it must not cost the stack trace
sub _guarded_capture ($self, $frames, %options) {
  return try_catch(
    sub { $self->_capture($frames, $options{skip_sdk_callers}) },
    sub ($error) {
      logger->error("Taking the local variables failed: $error");
      return undef;
    }
  );
}

sub _capture ($self, $frames, $skip_sdk_callers) {
  my $first = $self->_first_frame_to_take($frames, $skip_sdk_callers)
    // return undef;

  # Levels are counted frame by frame: not across frames left out of a
  # deep stack, nor for the frame next to them, whose subroutine they name
  my $omitted = Sentry::Internal::Stacktrace->omitted_frames($frames);
  $frames = [$frames->@[$first .. ($omitted ? $omitted->[0] - 2 : $#$frames)]];
  return undef if !@$frames;

  my $level = _pad_level_of($frames->[0]) // return undef;

  my ($text, @chosen) = (_MAX_TEXT);
  for my $index (0 .. $#$frames) {
    my $frame = $frames->[$index];
    my ($package, $file, $line, $subroutine) = $frame->@*;

    # PadWalker counts subroutine calls only: the variables in scope where
    # one was called are those one level further out
    my $is_eval = ($subroutine // '') eq '(eval)';
    $level++ if $index > 0 && !$is_eval;

    # An eval's frame has no level of its own: an eval block's repeats the
    # place of the eval, whose variables the next inner frame has; those
    # of a string eval are not those of the code around it
    next if $is_eval || $self->_code_of($package, $file) != _IN_APP;

    push @chosen, $self->_frame_variables($frames, $index, $level, \$text);
    last if @chosen >= _MAX_FRAMES || $text <= 0;
  }
  return \@chosen;
}

# The innermost frame not of the SDK: the thrower, or the application's call
# of the SDK. Helpers throwing for their caller (croak, CGI::Carp's die,
# which CGI::Carp makes every die of code compiled after it) are passed.
sub _first_frame_to_take ($self, $frames, $skip_sdk_callers) {
  for my $index (0 .. $frames->$#*) {
    my $code = $self->_code_of($frames->[$index]->@[0, 1]);
    next          if $code == _HELPER;
    return $index if $code != _SDK;
    return undef  if !$skip_sdk_callers;
  }
  return undef;
}

sub _frame_variables ($self, $frames, $index, $level, $text) {
  my ($package, $file, $line) = $frames->[$index]->@[0, 1, 2];
  return [
    $file, $line,
    _variables(
      $level + 2,
      _enclosing_subroutine($frames, $index),
      $Hidden{ $package // '' }, $text
    )
  ];
}

# The named subroutine the place of a frame is in, if any: frames name the
# called one. Code of eval blocks belongs to the subroutine around them.
sub _enclosing_subroutine ($frames, $index) {
  for my $outer ($frames->@[$index + 1 .. $#$frames]) {
    my $subroutine = $outer->[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE]
      // '';
    next
      if $subroutine eq '(eval)'
      && !defined $outer->[Sentry::Internal::Stacktrace::CALLER_EVALTEXT];
    return $subroutine =~ /::__ANON__\z|\A\(eval\)\z/ ? undef : $subroutine;
  }
  return undef;
}

# Counts one on the counter of that name: whether it is past $max this
# second. Of the system's monotonic clock: setting the time cannot repeat a
# second, nor can a test's frozen clock make it last for good.
sub _counts_over ($self, $name, $max) {
  my $second  = int Sentry::Internal::Clock::system_monotonic();
  my $counter = $self->{$name} //= [-1, 0];
  @$counter = ($second, 0) if $counter->[0] != $second;
  return $counter->[1]++ >= $max;
}

# The PadWalker level of the place of the given frame, seen from the caller
# of this: the frame is found on the current stack
sub _pad_level_of ($frame) {
  my ($file, $line) = $frame->@[1, 2];
  my $level = 0;
  for (my $depth = 1; my @caller = caller $depth; $depth++) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    $level++
      if $caller[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE] ne '(eval)';
    return $level if $caller[1] eq $file && $caller[2] == $line;
  }
  return undef;
}

# Asked for every frame of every die. Each string eval is a file of its
# own, so the answers are forgotten now and then.
sub _code_of ($self, $package, $file) {
  my $known = $self->{_code} //= {};
  %$known = () if keys %$known >= _MAX_REMEMBERED_CODE;
  return
    $known->{"$package\0$file"}
    //= Sentry::Internal::Stacktrace->is_helper_package($package) ? _HELPER
    : Sentry::Internal::Stacktrace->is_sdk_package($package)      ? _SDK
    : $self->origin->is_in_app($package, $file)                   ? _IN_APP
    :                                                               _LIB;
}

# A PadWalker level of _capture's caller, which is two more here. In scope
# are also the lexicals of the file, e.g. caches, which would be sent with
# every frame of it: of a named subroutine, only its own and those it uses
# are.
sub _variables ($level, $subroutine, $hidden, $text) {
  my $variables = PadWalker::peek_my($level);
  my $own       = _own_names($subroutine);

  # The first ones by name: a bigger hash would be sampled, varying
  my @names = sort grep {
    ($own ? exists $own->{$_} : /\A[\$\@%]/) && !($hidden && $hidden->{$_})
  } keys $variables->%*;
  my %values;
  if (@names > _MAX_BREADTH) {
    splice @names, _MAX_BREADTH - 1;
    $values{'...'} = Sentry::Internal::Normalizer::CUT;
  }

  # Each variable gets its share of what is left, so that a big one does
  # not leave the others without their nested values
  my ($left, $sharing) = (_MAX_NESTED_VALUES, scalar @names);
  for my $name (@names) {
    if ($$text <= 0) {
      $values{'...'} = Sentry::Internal::Normalizer::CUT;
      last;
    }
    my $reference = $variables->{$name};
    my $budget    = my $share = int($left / $sharing--);

    # Reading a tied scalar runs its FETCH. PadWalker hands some arrays and
    # hashes (e.g. ours) over as scalar references.
    $values{$name}
      = substr($name, 0, 1) ne '$' ? _unrolled($reference, \$budget, $text, 1)
      : tied $$reference           ? '[Object]'
      :                              _unrolled($$reference, \$budget, $text, 1);
    $left -= $share - $budget;
  }
  return \%values;
}

# The names of the variables of a subroutine, which do not change while it
# exists: remembered per subroutine
my %Own_names;

sub _own_names ($subroutine) {
  return undef if !defined $subroutine;
  my $code = do {
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    defined &$subroutine ? \&$subroutine : undef;
    }
    // return undef;
  my $known = $Own_names{$subroutine};
  return $known->[1] if $known && $known->[0] && $known->[0] == $code;

  %Own_names = () if keys %Own_names >= _MAX_REMEMBERED_CODE;
  my %names
    = map { ($_ => 1) } grep {/\A[\$\@%]/} keys PadWalker::peek_sub($code)->%*;
  $Own_names{$subroutine} = [$code, \%names];

  # Not keeping a redefined subroutine alive
  weaken $Own_names{$subroutine}[0];
  return \%names;
}

# A plain array or hash at $depth with its first values. Below the first
# level, the values copied are taken from $$budget, each container as one
# more (it costs more than a value): containers are looked into only while
# it lasts, so that a frame full of big structures costs about as much as
# one with a few. The characters of the strings and keys copied are taken
# from $$text, that of the whole stack: once it is used up, further values
# are left out like those beyond the breadth.
sub _unrolled ($value, $budget, $text, $depth) {
  my $type = ref $value;
  return _leaf($value, $text)                   if !$type || blessed $value;
  return _array($value, $budget, $text, $depth) if $type eq 'ARRAY';
  return _hash($value, $budget, $text, $depth)  if $type eq 'HASH';
  return _leaf($value, $text);
}

# The values of containers are mostly plain and short: they are copied
# without a call per value, see _leaf
sub _array ($array, $budget, $text, $depth) {
  return '[Array]' if tied @$array;
  my $last    = min($#$array, _MAX_BREADTH - 1);
  my $descend = $depth < _MAX_DEPTH;
  $$budget -= 1 + ($last + 1) if $depth > 1;
  my @values = map {
    $$text <= 0
      ? ()
      : ref $_ ? $descend && $$budget > 0
        ? _unrolled($_, $budget, $text, $depth + 1)
        : _leaf($_, $text)
      : !defined $_ ? $_
      : looks_like_number $_ && !_is_text($_)
      ? do                                  { $$text -= _NUMBER_LENGTH; $_ }
      : length $_ <= _MAX_VALUE_LENGTH ? do { $$text -= length;         $_ }
      : _leaf($_, $text)
  } @$array[0 .. $last];
  push @values, Sentry::Internal::Normalizer::CUT if @values < @$array;
  return \@values;
}

# Neither a hash being iterated (listing its keys would restart the loop),
# nor a tied one (whose methods may do I/O). The first keys in order, so
# that the same data shows the same keys; of a huge hash, any.
sub _hash ($hash, $budget, $text, $depth) {
  return '[Object]'
    if tied %$hash || Sentry::Internal::Normalizer::is_iterated($hash);

  my @keys;
  my $more = keys %$hash > _MAX_BREADTH;
  if (keys %$hash <= _MAX_SORTED_KEYS) {
    @keys = sort keys %$hash;
    splice @keys, _MAX_BREADTH;
  } else {
    while (@keys < _MAX_BREADTH && defined(my $key = each %$hash)) {
      push @keys, $key;
    }
    keys %$hash;    # resets the iterator
    @keys = sort @keys;
  }
  my $descend = $depth < _MAX_DEPTH;
  $$budget -= 1 + @keys if $depth > 1;

  # Keys are cut like values: none can be longer than all together
  my $key_length = length join q{}, @keys;
  $$text -= $key_length;
  my $cut = $key_length > _MAX_VALUE_LENGTH;

  my %values;
  for my $key (@keys) {
    if ($$text <= 0) {
      $more = 1;
      last;
    }
    my $value = $hash->{$key};
    $values{ $cut ? truncate($key, _MAX_VALUE_LENGTH) : $key }
      = ref $value
      ? $descend && $$budget > 0
        ? _unrolled($value, $budget, $text, $depth + 1)
        : _leaf($value, $text)
      : !defined $value ? $value
      : looks_like_number $value && !_is_text($value)
      ? do { $$text -= _NUMBER_LENGTH; $value }
      : length $value <= _MAX_VALUE_LENGTH
      ? do { $$text -= length $value; $value }
      : _leaf($value, $text);
  }
  $values{'...'} = Sentry::Internal::Normalizer::CUT if $more;
  return \%values;
}

# Numbers stay numbers: length would make them strings, also those of the
# application (see Sentry::Internal::Text::truncate), and formatting a
# float costs. They are counted as about as long as they are, text that
# looks like a number (e.g. from a database) as text. Objects
# are their own string; whether a class has one is remembered. Booleans for
# Sentry::Internal::JSON, as the Normalizer makes them.
my %Has_own_string;

sub _leaf ($value, $text) {
  my $type = ref $value;
  if (!$type) {
    return $value if !defined $value;
    if (looks_like_number $value && !_is_text($value)) {
      $$text -= _NUMBER_LENGTH;
      return $value;
    }
    $value = truncate($value, _MAX_VALUE_LENGTH)
      if length $value > _MAX_VALUE_LENGTH;
    $$text -= length $value;
    return $value;
  }
  if (blessed $value) {
    return $value if $value->isa('JSON::PP::Boolean');
    %Has_own_string = () if keys %Has_own_string >= _MAX_REMEMBERED_CODE;
    my $own = $Has_own_string{$type} //= !!overload::Method($value, '""');
    my $string
      = $own
      ? truncate(Sentry::Internal::Normalizer::own_string($value),
        _MAX_VALUE_LENGTH)
      : overload::StrVal($value);
    $$text -= length $string;
    return $string;
  }
  return '[Array]'  if $type eq 'ARRAY';
  return '[Object]' if $type eq 'HASH';
  return $$value ? \1 : \0
    if $type eq 'SCALAR' && Sentry::Internal::Normalizer::is_boolean($$value);
  return "$value";
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Stacktrace::LocalVariables - Internal: the variables of the frames of a stack

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Takes the
values of the lexical variables of the frames of the current stack with
L<PadWalker>, for the C<vars> of stack trace frames (see
L<Sentry::SDK/"include_local_variables">): of the frames of the
application, up to the innermost 50 and about 100,000 characters of
strings and keys per stack, up to 10 variables each, arrays and hashes with
their first 10 values, 3 levels deep with about 50 values below the first
level per frame. The values are copied right away, for up to 200
exceptions thrown per second. Events take up to 50 stacks with variables per second.

=cut
