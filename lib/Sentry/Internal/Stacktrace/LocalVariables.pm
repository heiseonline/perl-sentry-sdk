package Sentry::Internal::Stacktrace::LocalVariables;
use Sentry::Internal::Base -base;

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
# innermost frames of the application only, values three levels deep
# within a budget of values per frame, and none at all beyond 200 throws a
# second (a loop catching its own exceptions). The stacks sent per second
# are limited too, as in sentry-javascript, counted when an event takes
# them, so that exceptions caught by the application do not use up what
# reported ones may send. Stacks of the place an event is captured at
# (messages with attach_stacktrace, exceptions thrown nowhere the die
# handler saw) are taken there, as sentry-python does.
#
# The values are copied at once. References to the variables would keep
# objects alive (and their destructors, e.g. releasing locks, from running)
# as long as the exception is remembered. Objects are their string, as
# sentry-python takes their repr(); only their own stringification is
# called (see Sentry::Internal::Normalizer).
use constant {
  _MAX_FRAMES            => 5,
  _MAX_SENT_PER_SECOND   => 50,
  _MAX_THROWS_PER_SECOND => 200,
  _MAX_DEPTH             => 3,
  _MAX_NESTED_VALUES     => 50,
  _MAX_BREADTH           => 10,
  _MAX_VALUE_LENGTH      => 1024,
  _MAX_SORTED_KEYS       => 256,
  _MORE                  => '[MaxProperties ~]',
  _MAX_REMEMBERED_CODE   => 1000,
};

# What a frame's package and file tell
use constant { _SDK => 0, _HELPER => 1, _LIB => 2, _IN_APP => 3 };

has origin => sub { Sentry::Internal::Stacktrace::Origin->new };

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
  $frames = [$frames->@[$first .. $frames->$#*]];

  my $level = _pad_level_of($frames->[0]) // return undef;

  my @chosen;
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

    push @chosen, $self->_frame_variables($frames, $index, $level);
    last if @chosen >= _MAX_FRAMES;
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

sub _frame_variables ($self, $frames, $index, $level) {
  my ($file, $line) = $frames->[$index]->@[1, 2];
  return [
    $file, $line,
    _variables($level + 2, _enclosing_subroutine($frames, $index))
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
sub _variables ($level, $subroutine) {
  my $variables = PadWalker::peek_my($level);
  my $own       = _own_names($subroutine);

  # The first ones by name: a bigger hash would be sampled, varying
  my @names
    = sort grep { $own ? exists $own->{$_} : /\A[\$\@%]/ } keys $variables->%*;
  my %values;
  if (@names > _MAX_BREADTH) {
    splice @names, _MAX_BREADTH - 1;
    $values{'...'} = _MORE;
  }

  # Each variable gets its share of what is left, so that a big one does
  # not leave the others without their nested values
  my ($left, $sharing) = (_MAX_NESTED_VALUES, scalar @names);
  for my $name (@names) {
    my $reference = $variables->{$name};
    my $budget    = my $share = int($left / $sharing--);

    # Reading a tied scalar runs its FETCH. PadWalker hands some arrays and
    # hashes (e.g. ours) over as scalar references.
    $values{$name}
      = substr($name, 0, 1) ne '$' ? _unrolled($reference, \$budget, 1)
      : tied $$reference           ? '[Object]'
      :                              _unrolled($$reference, \$budget, 1);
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
# one with a few.
sub _unrolled ($value, $budget, $depth) {
  my $type = ref $value;
  return _leaf($value)                   if !$type || blessed $value;
  return _array($value, $budget, $depth) if $type eq 'ARRAY';
  return _hash($value, $budget, $depth)  if $type eq 'HASH';
  return _leaf($value);
}

# The values of containers are mostly plain and short: they are copied
# without a call per value, see _leaf
sub _array ($array, $budget, $depth) {
  return '[Array]' if tied @$array;
  my $last    = min($#$array, _MAX_BREADTH - 1);
  my $descend = $depth < _MAX_DEPTH;
  $$budget -= 1 + ($last + 1) if $depth > 1;
  return [
    (
      map {
            ref $_
          ? $descend && $$budget > 0
            ? _unrolled($_, $budget, $depth + 1)
            : _leaf($_)
          : !defined $_
          || looks_like_number $_ || length $_ <= _MAX_VALUE_LENGTH
            ? $_
            : _leaf($_)
      } @$array[0 .. $last]
    ),
    $last < $#$array ? _MORE : ()
  ];
}

# Neither a hash being iterated (listing its keys would restart the loop),
# nor a tied one (whose methods may do I/O). The first keys in order, so
# that the same data shows the same keys; of a huge hash, any.
sub _hash ($hash, $budget, $depth) {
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
  my %values;
  for my $key (@keys) {
    my $value = $hash->{$key};
    $values{$key}
      = ref $value
      ? $descend && $$budget > 0
        ? _unrolled($value, $budget, $depth + 1)
        : _leaf($value)
      : !defined $value
      || looks_like_number $value || length $value <= _MAX_VALUE_LENGTH
        ? $value
        : _leaf($value);
  }
  $values{'...'} = _MORE if $more;
  return \%values;
}

# Numbers stay numbers: length would make them strings, also those of the
# application (see Sentry::Internal::Text::truncate); they are short anyway. Objects
# are their own string; whether a class has one is remembered. Booleans for
# Sentry::Internal::JSON, as the Normalizer makes them.
my %Has_own_string;

sub _leaf ($value) {
  my $type = ref $value;
  if (!$type) {
    return $value
      if !defined $value
      || looks_like_number $value
      || length $value <= _MAX_VALUE_LENGTH;
    return truncate($value, _MAX_VALUE_LENGTH);
  }
  if (blessed $value) {
    return $value if $value->isa('JSON::PP::Boolean');
    %Has_own_string = () if keys %Has_own_string >= _MAX_REMEMBERED_CODE;
    my $own = $Has_own_string{$type} //= !!overload::Method($value, '""');
    return overload::StrVal($value) if !$own;
    return truncate(Sentry::Internal::Normalizer::own_string($value),
      _MAX_VALUE_LENGTH);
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
L<Sentry::SDK/"include_local_variables">): of the innermost 5 frames of the
application, up to 10 variables each, arrays and hashes with their first
10 values, 3 levels deep with about 50 values below the first level per
frame. The values are copied right away, for up to 200 exceptions thrown
per second. Events take up to 50 stacks with variables per second.

=cut
