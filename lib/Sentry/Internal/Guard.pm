package Sentry::Internal::Guard;
use Sentry::Internal::Base;

use Scalar::Util                           qw(refaddr weaken);
use Sentry::Internal::Logger               qw(logger);
use Sentry::Scope                          ();
use Sentry::Internal::Stacktrace::Registry ();
use Sentry::Internal::Try                  qw(try_catch);

# Its frames sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

use constant { _ON_UNWIND => 0, _ERRSV => 1, _DIES => 2, _ARGUMENTS => 3 };

# Code of the SDK around the application's (spans, requests) learns that it
# failed without catching the exception: catching needs a rethrow, which
# calls the application's die handler once more per layer and makes the
# code run inside an eval ($^S) that is not the application's. The guard's
# destructor runs while perl unwinds the block holding it.

# The die handler (see Sentry::Integration::DieHandler) tells of every
# exception: how many it saw, the latest, and the height of the eval
# catching it (the frames from the outermost to it; 0 if none catches it,
# undef if unknown). $@ alone does not tell: perl does not set it for an
# exception ending the program, and it keeps an exception caught inside
# the guard's block when the program exits. Package variables for local.
my $Dies = 0;
## no critic (Variables::ProhibitPackageVars)
our ($Thrown, $Catching_height);
## use critic

# Whether a guard capturing its block's exception is on the stack: the die
# handler leaves an exception ending the program to it. Package variable for
# local.
our $Captures_uncaught = 0;    ## no critic (Variables::ProhibitPackageVars)

# $on_unwind->($failed, $error, @arguments) runs if the guard goes away
# before dismiss, e.g. when perl unwinds its block: with the exception, if
# perl tells, or undef (e.g. exit with an error status). Not failed after
# exit(0) and loop control leaving the block. Arguments instead of a
# closure: guards are made for every instrumented call.
sub new ($class, $on_unwind, @arguments) {
  my $self = bless [$on_unwind, $@, $Dies, \@arguments], $class;

  # Without keeping an exception object alive
  weaken $self->[_ERRSV] if ref $self->[_ERRSV];
  return $self;
}

sub dismiss ($self) {
  undef $self->[_ON_UNWIND];
  return;
}

sub DESTROY ($self) {
  my $on_unwind = $self->[_ON_UNWIND] or return;

  # The SDK's objects may be gone
  return if ${^GLOBAL_PHASE} eq 'DESTRUCT';

  my $error  = $self->_error;
  my $failed = defined $error || $? != 0;

  # Perl ends the program with $! or $? as exit status. The exception is
  # the one for guards further out, also if code in $on_unwind throws one.
  # Hooks it runs see $@ as a destructor does without the SDK: the
  # exception perl unwinds with, or what the caller had.
  local $@ = $@;
  local ($!, $?);                                                     ## no critic (Variables::RequireInitializationForLocalVars)
  local ($Thrown, $Catching_height) = ($Thrown, $Catching_height);    ## no critic (Variables::ProhibitLocalVars)
  my $arguments = $self->[_ARGUMENTS];
  try_catch(
    sub { $on_unwind->($failed, $error, $arguments->@*) },
    sub ($e) { logger->error("Integration failed: $e") }
  );
  return;
}

# The exception perl unwinds the guard's frame with
sub _error ($self) {
  if ($Dies > $self->[_DIES] && defined $Catching_height) {
    return $Thrown                                        if !$Catching_height;
    return $Catching_height < _height() ? $Thrown : undef if _is_errsv($Thrown);
  }
  return _thrown($self->[_ERRSV]);
}

# The frames from the outermost to the one holding the guard, seen from its
# destructor: above that frame are this, DESTROY, and the eval perl calls
# DESTROY in
use constant _DESTROY_FRAMES => 3;

sub _height () {
  my $height = 0;
  $height++ while caller $height;
  return $height - _DESTROY_FRAMES;
}

sub _is_errsv ($exception) {
  my $now = $@;
  return
      ref $exception
    ? ref $now && refaddr $now == refaddr $exception
    : defined $exception && !ref $now && $now eq $exception;
}

# Without the die handler seeing the exception: perl sets $@ before it
# unwinds the stack to an eval, to an exception other than the one in $@
# when the guard was made. A block rethrowing that one (`die $@` of an
# earlier eval of the caller), and an exit after an exception caught inside
# are not told apart.
sub _thrown ($before) {
  my $now = $@;
  return undef
    if !defined $now || (!ref $now && $now eq '') || _is_errsv($before);
  return $now;
}

# Calls $code in the caller's context. If it fails, $on_unwind runs while
# perl unwinds (see new), otherwise $on_return->(@result) before the result
# is returned. The code's $! and $? are what the caller gets.
sub call ($class, $code, $on_unwind, $on_return = undef) {
  my $want  = wantarray;
  my $guard = $class->new($on_unwind);
  my @result;
  if    ($want)         { @result = $code->() }
  elsif (defined $want) { $result[0] = $code->() }
  else                  { $code->() }
  $guard->dismiss;

  if ($on_return) {
    my ($errno, $child_error) = (0+ $!, $?);
    try_catch(sub { $on_return->(@result) },
      sub ($e) { logger->error("Integration failed: $e") });
    ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
  }
  return $want ? @result : $result[0];
}

# Like call, for code of the SDK capturing the exception $on_unwind gets
# (e.g. a framework's request): it gets also one ending the program, which
# the die handler then does not capture itself. The exception counts as
# reported, also if $on_unwind captured another one standing for it (e.g.
# the exception of a run mode for CGI::Application's "Error executing run
# mode"): code catching and rethrowing it must not report it again.
sub capturing ($class, $code, $on_unwind, $on_return = undef) {
  local $Captures_uncaught = 1;    ## no critic (Variables::ProhibitLocalVars)
  return $class->call(
    $code,
    sub ($failed, $error, @) {
      $on_unwind->($failed, $error);
      Sentry::Internal::Stacktrace::Registry->mark_reported($error,
        Sentry::Scope->get_isolation_scope)
        if defined $error;
    },
    $on_return
  );
}

# For the die handler, at every die
sub thrown ($class, $exception, $catching_height) {
  $Dies++;
  ($Thrown, $Catching_height) = ($exception, $catching_height);

  # Perl holds one in flight to an eval, but maybe not one ending the program
  weaken $Thrown if ref $Thrown && $catching_height;
  return;
}

# For the die handler: whether a guard on the stack captures the exception
# ending the program, which it hands over as $exception
sub hand_over_uncaught ($class, $exception) {
  $Thrown = $exception;
  return $Captures_uncaught;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Guard - Internal: notices code failing without catching its exception

=head1 SYNOPSIS

  use Sentry::Internal::Guard;

  my @result = Sentry::Internal::Guard->call(
    sub { $orig->(@args) },
    sub ($failed, $error) { $span->set_status('error') if $failed },
    sub (@result) { $span->set_status('ok') },
  );

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Code of
the SDK around the application's (spans, requests of frameworks) learns
that the code failed from the destructor of a guard, which runs while perl
unwinds the stack. The exception is neither caught nor rethrown: the
application's C<$SIG{__DIE__}> runs once per C<die>, C<$^S> and C<$@> are
as without the SDK.

=cut
