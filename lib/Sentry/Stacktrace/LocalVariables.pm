package Sentry::Stacktrace::LocalVariables;
use Sentry::Base -base;

use Sentry::Logger             qw(logger);
use Sentry::Normalizer         ();
use Sentry::Stacktrace         ();
use Sentry::Stacktrace::Origin ();
use Sentry::Try                qw(try_catch);
use Time::HiRes                ();

# The values of the lexical variables of the frames of a stack, as Sentry's
# frame vars. Perl unwinds the frames of an exception before anything can
# capture it, so they are taken where it is thrown: by the die handler, at
# every die, also of exceptions caught right away. That bounds the work: a
# few frames, application code first, a limited amount of data each, and
# a limited number of stacks per second, like sentry-javascript's
# LocalVariables integration. Stacks of the place an event is captured at
# (messages with attach_stacktrace, exceptions thrown nowhere the die
# handler saw) are taken there, as sentry-python does.
#
# The values are serialized at once. References to the variables would keep
# objects alive (and their destructors, e.g. releasing locks, from running)
# as long as the exception is remembered.

# Data bags are limited to a depth of 5 and a breadth of 10 like in
# sentry-python. Objects are their string, not their TO_JSON data, as
# sentry-python takes their repr(); only their own stringification is
# called (see Sentry::Normalizer).
use constant {
  _MAX_FRAMES          => 5,
  _MAX_PER_SECOND      => 50,
  _DEPTH               => 5,
  _MAX_BREADTH         => 10,
  _MAX_VALUES          => 50,
  _MAX_VALUE_LENGTH    => 1024,
  _MAX_REMEMBERED_CODE => 1000,
};

# What a frame's package and file tell
use constant { _SDK => 0, _HELPER => 1, _LIB => 2, _IN_APP => 3 };

has origin => sub { Sentry::Stacktrace::Origin->new };

has _normalizer => sub {
  Sentry::Normalizer->new(
    depth            => _DEPTH,
    max_breadth      => _MAX_BREADTH,
    max_value_length => _MAX_VALUE_LENGTH,
    max_nodes        => _MAX_VALUES,
  );
};

# An optional dependency. Searching it sets $! (perl's exit status if the
# program dies) and $@, and a missing one would reach the application's die
# handler.
sub is_available ($package) {
  state $available = do {
    ## no critic (Variables::RequireInitializationForLocalVars)
    local ($!, $@, $SIG{__DIE__});
    ## use critic
    my $loaded = eval { require PadWalker; PadWalker->VERSION('2.0'); 1 };
    !!$loaded;
  };
  return $available;
}

# The variables of $frames, the current stack in caller() layout (see
# Sentry::Stacktrace->from_caller) seen from a caller of this, where an
# exception is thrown: [[file, line, {name => value}], ...], innermost
# first, for the frames chosen. Undef if this cannot tell, too many were
# taken lately or the SDK threw it: its own exceptions, e.g. of optional
# modules it tries to load, must not use up what the application's may take.
sub capture ($self, $frames) {
  return $self->_guarded_capture($frames, skip_sdk_callers => !!0);
}

# Like capture, for $frames of the place where the SDK was called to capture
# an event: from the application's call on, the SDK's frames leading there
# are no throw of its own
sub capture_from_caller ($self, $frames) {
  return $self->_guarded_capture($frames, skip_sdk_callers => !!1);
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
  return undef if !$self->is_available;

  my $first = $self->_first_frame_to_take($frames, $skip_sdk_callers)
    // return undef;
  return undef if $self->_is_exhausted;
  $frames = [$frames->@[$first .. $frames->$#*]];

  my $level = _pad_level_of($frames->[0]) // return undef;

  my (@in_app, @others);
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
    next if $is_eval;

    my $code = $self->_code_of($package, $file);
    next if $code == _SDK || $code == _HELPER;
    push @{ $code == _IN_APP ? \@in_app : \@others },
      { index => $index, level => $level };
  }

  my @chosen
    = sort { $a->{level} <=> $b->{level} } splice @{ [@in_app, @others] }, 0,
    _MAX_FRAMES;
  return [map { $self->_frame_variables($frames, $_) } @chosen];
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

sub _frame_variables ($self, $frames, $chosen) {
  my ($index, $level) = $chosen->@{qw(index level)};
  my ($file,  $line)  = $frames->[$index]->@[1, 2];
  return [
    $file, $line,
    $self->_variables($level + 2, _enclosing_subroutine($frames, $index))
  ];
}

# The named subroutine the place of a frame is in, if any: frames name the
# called one. Code of eval blocks belongs to the subroutine around them.
sub _enclosing_subroutine ($frames, $index) {
  for my $outer ($frames->@[$index + 1 .. $#$frames]) {
    my $subroutine = $outer->[Sentry::Stacktrace::CALLER_SUBROUTINE] // '';
    next
      if $subroutine eq '(eval)'
      && !defined $outer->[Sentry::Stacktrace::CALLER_EVALTEXT];
    return $subroutine =~ /::__ANON__\z|\A\(eval\)\z/ ? undef : $subroutine;
  }
  return undef;
}

sub _is_exhausted ($self) {
  my $second = int Time::HiRes::time;
  if (($self->{_second} // -1) != $second) {
    $self->{_second} = $second;
    $self->{_taken}  = 0;
  }
  return $self->{_taken}++ >= _MAX_PER_SECOND;
}

# The PadWalker level of the place of the given frame, seen from the caller
# of this: the frame is found on the current stack
sub _pad_level_of ($frame) {
  my ($file, $line) = $frame->@[1, 2];
  my $level = 0;
  for (my $depth = 1; my @caller = caller $depth; $depth++) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    $level++      if $caller[Sentry::Stacktrace::CALLER_SUBROUTINE] ne '(eval)';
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
    //= Sentry::Stacktrace->is_helper_package($package) ? _HELPER
    : Sentry::Stacktrace->is_sdk_package($package)      ? _SDK
    : $self->origin->is_in_app($package, $file)         ? _IN_APP
    :                                                     _LIB;
}

# A PadWalker level of capture's caller, which is two more here. In scope are
# also the lexicals of the file, e.g. caches, which would be sent with every
# frame of it: of a named subroutine, only its own and those it uses are.
sub _variables ($self, $level, $subroutine) {
  my $variables = PadWalker::peek_my($level);
  my $own       = _own_variables($subroutine);

  # The first ones by name: a bigger hash would be sampled, varying
  my @names = sort grep { /\A[\$\@%]/ && (!$own || exists $own->{$_}) }
    keys $variables->%*;
  my %values;
  if (@names > _MAX_BREADTH) {
    splice @names, _MAX_BREADTH - 1;
    $values{'...'} = '[MaxProperties ~]';
  }
  for my $name (@names) {

    # Reading a tied scalar runs its FETCH
    my $reference = $variables->{$name};
    $values{$name}
      = substr($name, 0, 1) ne '$' ? $reference
      : tied $$reference           ? '[Object]'
      :                              $$reference;
  }
  return $self->_normalizer->normalize(\%values);
}

sub _own_variables ($subroutine) {
  return undef if !defined $subroutine;
  my $code = do {
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    defined &$subroutine ? \&$subroutine : undef;
    }
    // return undef;
  return PadWalker::peek_sub($code);
}

1;

=encoding utf8

=head1 NAME

Sentry::Stacktrace::LocalVariables - Internal: the variables of the frames of a stack

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Takes the
values of the lexical variables of the frames of the current stack with
L<PadWalker>, for the C<vars> of stack trace frames (see
L<Sentry::SDK/"include_local_variables">): of up to 5 frames, application
code first, without those of the SDK, for up to 50 stacks per second. The
values are copied right away, limited in depth, breadth, length and
number.

=cut
