package Sentry::Internal::Phases;
use Sentry::Internal::Base;

use Carp                             qw(croak);
use List::Util                       qw(none);
use Scalar::Util                     qw(weaken);
use Sub::Util                        qw(set_subname);
use Sentry::Instrumentation::Outcome ();
use Sentry::Internal::Guard          ();
use Sentry::Internal::Logger         qw(logger);
use Sentry::Internal::Process        ();

# The original code is called from here: carp, croak and DBIx::Class
# report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);
Sentry::Internal::Base::hide_from_dbix_class_carp(__PACKAGE__);

# The code of the SDK around an instrumented call, in phases: only they
# run in an eval, the original code never. An eval around it would catch
# the application's exception and throw it again, which calls the
# application's $SIG{__DIE__} once more per instrumented layer, and makes
# $^S true for an exception nothing of the application catches.

use constant {
  _NAME           => 0,
  _BEFORE         => 1,
  _ARGUMENTS      => 2,
  _AFTER          => 3,
  _FINALLY        => 4,
  _RESULT         => 5,
  _SCALAR_IN_VOID => 6,
  _OWNER          => 7,

  # Which phases the set has, decided once: the call takes no detours
  _PREPARES => 8,     # before or arguments
  _ENDS     => 9,     # after or finally: a guard for the unwinding call
  _OBSERVES => 10,    # after, finally or result: an outcome
  _RETURNED => 11,    # the phases once the original returned
  _UNWOUND  => 12,    # those while perl unwinds it

  # The phase set, integration, context and original code
  _CALL_LEADING => 4,
};

my %SLOT = (
  before    => _BEFORE,
  arguments => _ARGUMENTS,
  after     => _AFTER,
  finally   => _FINALLY,
  result    => _RESULT,
);
my %PHASE_OF_SLOT = reverse %SLOT;

# The phase sets made, weakly: what the SDK instruments, for tests that go
# through all of them
my @Made;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__, sub { @Made = () });

# The test seam, see with_hook. A package variable for local.
our $Hook;    ## no critic (Variables::ProhibitPackageVars)

# Phases of the integration class $owner for the call $name.
# $phases: { before, arguments, after, finally, result } code refs, and
# scalar_in_void; see Sentry::Integration::Base's patch. Dies on anything
# else: a misspelt phase would never run.
sub new ($class, $owner, $name, $phases) {
  croak "Phases of $name: a hash of code refs, not $phases"
    if ref $phases ne 'HASH';
  my @unknown
    = grep { !$SLOT{$_} && $_ ne 'scalar_in_void' } sort keys $phases->%*;
  croak "Phases of $name: unknown @unknown" if @unknown;
  my @not_code = grep { defined $phases->{$_} && ref $phases->{$_} ne 'CODE' }
    sort keys %SLOT;
  croak "Phases of $name: @not_code no code" if @not_code;
  croak "Phases of $name: none" if none { $phases->{$_} } keys %SLOT;

  my $self = bless [], $class;
  $self->[_OWNER]          = $owner;
  $self->[_NAME]           = $name;
  $self->[$SLOT{$_}]       = $phases->{$_} for keys %SLOT;
  $self->[_SCALAR_IN_VOID] = !!$phases->{scalar_in_void};
  $self->[_PREPARES]       = !!($self->[_BEFORE] || $self->[_ARGUMENTS]);
  $self->[_ENDS]           = !!($self->[_AFTER]  || $self->[_FINALLY]);
  $self->[_OBSERVES]       = $self->[_ENDS] || !!$self->[_RESULT];
  $self->[_RETURNED]       = [grep { $self->[$_] } _AFTER, _FINALLY, _RESULT];
  $self->[_UNWOUND]        = [grep { $self->[$_] } _AFTER, _FINALLY];
  push @Made, $self;
  weaken $Made[-1];
  return $self;
}

sub name ($self) { $self->[_NAME] }

# The class of the integration whose phases they are
sub owner ($self) { $self->[_OWNER] }

sub has_phase ($self, $phase) {
  return !!$self->[$SLOT{$phase} // croak "No phase $phase"];
}

# Calls $orig with @args in the caller's context, the phases around it:
#   before    ($integration, $context, @args)  the state of the call; an
#             empty list leaves the call to $orig alone
#   arguments ($integration, $context, $state, @args)  the arguments
#             $orig gets instead
#   after     ($integration, $context, $state, $outcome)  once $orig
#             returned or while perl unwinds its exception
#   finally   (as after)  after it, also if after failed
#   result    (as after)  the result the caller gets instead, if $orig
#             returned
# A phase that dies is logged and has no effect; a failed before leaves the
# call alone. @args stay aliased to the caller's variables, unless the
# arguments phase replaced them. $! and $? are what the caller left for
# $orig, and what $orig left for the caller. Without signature: aliases.
sub call {    ## no critic (Subroutines::RequireArgUnpacking)
  my ($self, $integration, $context, $orig) = splice @_, 0, _CALL_LEADING;
  my ($errno, $child_error) = (0+ $!, $?);

  # before and arguments in one eval (inline: every instrumented call
  # passes here): whether the call is recorded, not if before returned
  # nothing or died; its state; the arguments the original gets instead,
  # undef if arguments died. Both get the caller's arguments aliased.
  my ($recorded, $state, $replaced) = (!!1, undef, undef);
  if ($self->[_PREPARES]) {
    my $slot = _BEFORE;
    local ($@, $SIG{__DIE__});    ## no critic (Variables::RequireInitializationForLocalVars)
    eval {
      if (my $before = $Hook ? $self->_code(_BEFORE) : $self->[_BEFORE]) {
        my @state = $before->($integration, $context, @_);
        ($recorded, $state) = (!!@state, $state[0]);
      }
      if (
        $recorded
        && (my $arguments
          = $Hook ? $self->_code(_ARGUMENTS) : $self->[_ARGUMENTS])
      ) {
        $slot     = _ARGUMENTS;
        $replaced = [$arguments->($integration, $context, $state, @_)];
      }
      1;
    } or do {
      $self->_failed($slot, $@);
      $recorded = !!0 if $slot == _BEFORE;
    };
  }
  if (!$recorded) {
    ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
    return $orig->(@_);
  }

  # No phase sees the result, which scalar_in_void is for: the state
  # lives until the original returned
  if (!$self->[_OBSERVES]) {
    ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
    return $orig->(@{ $replaced // \@_ });
  }

  # Once before returned its state, after and finally run whatever fails:
  # nothing escapes the eval above before the guard is armed
  my $want      = wantarray;
  my $call_want = !defined $want && $self->[_SCALAR_IN_VOID] ? !!0 : $want;
  my $guard
    = $self->[_ENDS]
    && Sentry::Internal::Guard->new(\&_unwound, $self, $integration, $context,
      $state, $call_want, !!$replaced);

  my $args = $replaced // \@_;
  ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
  my @result;
  if    ($call_want)         { @result = $orig->(@$args) }
  elsif (defined $call_want) { $result[0] = $orig->(@$args) }
  else                       { $orig->(@$args) }
  $guard->dismiss if $guard;
  ($errno, $child_error) = (0+ $!, $?);
  $self->_end(
    $integration,
    $context, $state,
    Sentry::Instrumentation::Outcome->returned(
      $call_want, !!$replaced, \@result
    ),
    \@result
  );
  ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return $want ? @result : $result[0];
}

# For Sentry::Instrumentation::Patcher::around, where the phases run
# whatever the client: with $integration if given, without context. Not in
# global destruction, as guarded (see Sentry::Instrumentation).
sub wrapper ($self, $integration = undef) {
  return sub {
    my $orig = shift;
    return $orig->(@_) if ${^GLOBAL_PHASE} eq 'DESTRUCT';
    unshift @_, $self, $integration, undef, $orig;
    goto &call;
  };
}

# For Sentry::Instrumentation::Patcher::around, where the integration and
# context are found per call: $resolve returns them, or nothing for a call
# the phases leave alone. Not in global destruction, as guarded (see
# Sentry::Instrumentation).
sub resolving_wrapper ($self, $resolve) {
  return sub {
    my $orig = shift;
    return $orig->(@_) if ${^GLOBAL_PHASE} eq 'DESTRUCT';
    my ($integration, $context) = $resolve->() or return $orig->(@_);
    unshift @_, $self, $integration, $context, $orig;
    goto &call;
  };
}

# A frame like those of the wrappers (see Sentry::Instrumentation::Patcher):
# code naming the place of an error by the subroutines on the stack
# (DBIx::Class, Carp::Clan) skips anonymous ones, and the SDK does not take
# it for a call of its API
set_subname(__PACKAGE__ . '::__ANON__', \&call);

sub _unwound ($failed, $error, $self, $integration, $context, $state, $want,
  $replaced) {
  $self->_end(
    $integration,
    $context, $state,
    Sentry::Instrumentation::Outcome->unwound(
      $failed, $error, $want, $replaced
    )
  );
  return;
}

# after, finally and result (once the original returned, replacing
# @$result), in one eval: one failing, the next ones run in a new one
sub _end ($self, $integration, $context, $state, $outcome, $result = undef) {
  local ($@, $SIG{__DIE__});    ## no critic (Variables::RequireInitializationForLocalVars)
  my $ending = $result ? $self->[_RETURNED] : $self->[_UNWOUND];
  my $ended  = 0;
  return if eval {
    for my $slot (@$ending) {
      my $code = $Hook ? $self->_code($slot) : $self->[$slot];
      if ($slot == _RESULT) {
        @$result = $code->($integration, $context, $state, $outcome);
      } else {
        $code->($integration, $context, $state, $outcome);
      }
      $ended++;
    }
    1;
  };

  # One failed: each of the others in an eval of its own
  $self->_failed($ending->[$ended], $@);
  for my $slot ($ending->@[$ended + 1 .. $#$ending]) {
    eval {
      my $code = $Hook ? $self->_code($slot) : $self->[$slot];
      if ($slot == _RESULT) {
        @$result = $code->($integration, $context, $state, $outcome);
      } else {
        $code->($integration, $context, $state, $outcome);
      }
      1;
    } or $self->_failed($slot, $@);
  }
  return;
}

# The code of a phase, or what the test seam puts in its place
sub _code ($self, $slot) {
  my $code = $self->[$slot] or return undef;
  return $Hook
    ? $Hook->($self->[_NAME], $PHASE_OF_SLOT{$slot}) // $code
    : $code;
}

# A phase died: the SDK's exception, logged. The application's die handler
# never saw it, and $@ stays the application's.
sub _failed ($self, $slot, $error) {
  logger->error(
    "$self->[_NAME]: $PHASE_OF_SLOT{$slot} failed, the call was not affected: $error"
  );
  return;
}

# For tests: $hook->($name, $phase) runs at the start of each phase while
# $code runs, in the phase's eval. It may die, or return code that runs in
# place of the phase.
sub with_hook ($class, $hook, $code) {
  local $Hook = $hook;    ## no critic (Variables::ProhibitLocalVars)
  return $code->();
}

# For tests: the phase sets of everything instrumented
sub made ($class) {
  return grep {defined} @Made;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Phases - Internal: the SDK's code around an instrumented call

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Integration::Base/"patch"> runs for a wrapped method: the phases
of the integration, each in an eval of its own, around the original code,
which runs outside of any eval.

=head1 FOR TESTS

=head2 with_hook

  Sentry::Internal::Phases->with_hook(
    sub ($name, $phase) { die "injected\n" if $phase eq 'after'; undef },
    sub { $dbh->do('SELECT 1') },
  );

=head2 made

All phase sets made, for tests going through them.

=cut
