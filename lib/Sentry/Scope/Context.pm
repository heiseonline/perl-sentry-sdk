package Sentry::Scope::Context;
use Sentry::Internal::Base;

use Carp                     qw(croak);
use List::Util               qw(any);
use Scalar::Util             qw(blessed);
use Sentry::Internal::Logger qw(logger);

# The callbacks of run and bind are the application's: croak and carp
# report its frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# The isolation and the current scope of a unit of work, like the context
# of sentry-python's contextvars. The global scope is not part of it: it is
# the process's, and a callback bound before init must see the client init
# gave it.

sub new ($class, %scopes) {
  my @names = sort keys %scopes;
  croak 'Sentry::Scope::Context->new needs an isolation and a current scope'
    if "@names" ne 'current isolation'
    || any { !blessed $_ || !$_->isa('Sentry::Scope') } values %scopes;
  return bless {%scopes}, $class;
}

sub isolation ($self) { return $self->{isolation} }
sub current   ($self) { return $self->{current} }

# Clones of both: data set in the unit of work stays in it
sub clone ($self) {
  return ref($self)->new(map { ($_ => $self->{$_}->clone) } keys $self->%*);
}

## no critic (Variables::ProhibitPackageVars, Variables::ProhibitLocalVars)
# The context in effect, and the token that put it in effect (see enter).
# A frame is replaced as a whole, never changed: the frame a token restores
# stays what it was. Localized by run: leaving a block restores the frame
# before it, however the block is left, and the tokens entered in the block
# end with it.
our $Frame;

sub active ($class) { return $Frame->{context} }

sub run ($class, $context, $cb, @args) {
  _check($context);
  local $Frame = { context => $context };
  return $cb->(@args);
}

# The active context needs no check per call
sub bind ($class, $cb) {
  my $context = $Frame->{context};
  return sub {
    local $Frame = { context => $context };
    return $cb->(@_);
  };
}
## use critic

# For units of work no block can enclose, e.g. the phases of a request
# served by mod_perl: in effect until the token is restored
sub enter ($class, $context) {
  _check($context);
  my $token = bless { previous => $Frame }, 'Sentry::Scope::Context::Token';
  $Frame = { context => $context, token => $token };
  return $token;
}

# Internal (Sentry::Scope->_reset, FastCGI): puts $context in effect in
# place of the active one. The tokens entered before still restore what
# was in effect before them.
sub replace ($class, $context) {
  _check($context);
  my $previous = $Frame->{context};
  $Frame = { $Frame->%*, context => $context };
  return $previous;
}

# For threads whose scheduler unwinds no `local` (see
# Sentry::Integration::Coro): puts in effect a context, or what an earlier
# swap returned, and returns what was in effect, with the blocks and tokens
# it was in, for a later swap
sub swap ($class, $state) {
  my $saved = bless { frame => $Frame }, 'Sentry::Scope::Context::Saved';
  if (blessed $state && $state->isa('Sentry::Scope::Context::Saved')) {
    $Frame = $state->{frame};
  } else {
    _check($state);
    $Frame = { context => $state };
  }
  return $saved;
}

sub _check ($context) {
  croak 'Not a Sentry::Scope::Context: ' . ($context // 'undef')
    if !blessed $context || !$context->isa(__PACKAGE__);
  return;
}

# The token's only method, here with the frames it restores. Like leaving
# nested blocks: restoring a token restores what was in effect
# before it, also when tokens entered later are still in effect, which
# end with it. Not if it was restored before, or if it was entered outside
# the block in effect, or inside one that was left: leaving the block
# restores the context before it, which this token would overwrite.
sub Sentry::Scope::Context::Token::restore ($token) {
  return !!0 if $token->{restored};

  my @ended;
  my $frame = $Frame;
  while (my $entered = $frame->{token}) {
    push @ended, $entered;
    if ($entered == $token) {
      $Frame = $token->{previous};
      # Restored tokens hold no frames: those may hold large scopes
      %$_ = (restored => !!1) for @ended;
      return !!1;
    }
    $frame = $entered->{previous};
  }

  logger->log(
    'Scope context token not restored: entered outside the block in effect,'
      . ' or in one that was left',
    __PACKAGE__
  );
  return !!0;
}

# Puts the first context in effect; loaded here as well for code using
# this module alone
require Sentry::Scope;

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Scope::Context - The isolation and current scope in effect

=head1 SYNOPSIS

  use Sentry::Scope::Context ();

  # Captured now, in effect later
  my $context = Sentry::Scope::Context->active;
  $loop->on(done => sub {
    Sentry::Scope::Context->run($context, sub { Sentry::SDK->capture_message('done') });
  });

  # A unit of work that no block encloses
  my $token = Sentry::Scope::Context->enter(Sentry::Scope::Context->active->clone);
  ...
  $token->restore;

=head1 DESCRIPTION

The scopes code running now writes to and captures with (see
L<https://develop.sentry.dev/sdk/foundations/state-management/scopes/>): an isolation scope
(per request, job or other unit of work) and a current scope (per block of
L<Sentry::SDK/"with_scope">). A context is a value: which scopes it holds
never changes, the scopes themselves do.

Code that runs later than it was set up (callbacks of non-blocking code,
the phases of a server's request) takes the context along, put in effect
for a block with L</run>, or with a token that L</enter> returns and its
C<restore> ends. The SDK's integrations do this for the requests of web
servers, the callbacks of L<AnyEvent>, L<Mojo::IOLoop>, L<Future> and
L<IO::Async>, and the threads of L<Coro>; L<Sentry::Scope/"bind_scopes"> is
L</bind>.

The global scope is not part of a context: it is the process's.

=head1 CONSTRUCTOR

=head2 new

  my $context = Sentry::Scope::Context->new(
    isolation => $isolation_scope,
    current   => $current_scope,
  );

Dies unless given both, as L<Sentry::Scope> objects.

=head1 METHODS

=head2 isolation, current

The scopes.

=head2 clone

A context with clones of both scopes: what is set in it does not reach
this one.

=head1 CLASS METHODS

=head2 active

The context in effect.

=head2 run

  my @result = Sentry::Scope::Context->run($context, $cb, @args);

Calls the callback with the arguments and the context in effect, and
returns its result. However the callback ends, the context before is in
effect afterwards, and the tokens L<entered|/enter> in the callback and
not restored end with it.

=head2 bind

  my $bound = Sentry::Scope::Context->bind(sub (@args) { ... });

A callback that L</run>s the given one in the context in effect now,
whenever and wherever it is called.

=head2 enter

  my $token = Sentry::Scope::Context->enter($context);

Puts the context in effect until the returned token is restored, for units
of work that no block encloses (e.g. the phases of a request under
mod_perl). Prefer L</run> where a block does. A token that is never
restored keeps the contexts before it, and those of the tokens entered
after it in the same block, until that block is left: restore it however
the unit of work ends.

=head2 swap

  my $saved = Sentry::Scope::Context->swap($context_or_saved);

Internal, for threads whose scheduler does not unwind C<local>, such as those of
L<Coro> (see L<Sentry::Integration::Coro>): puts the given context in
effect, or what an earlier C<swap> returned, and returns what was in effect
until now, for a later C<swap>. Unlike L</enter>, this takes along the
blocks of L</run> and the tokens the thread is in.

=head2 replace

Internal: puts the context in effect in place of the one in effect, and
returns that one. The tokens entered before still restore what was in
effect before them.

=head1 TOKENS

=head2 restore

  my $restored = $token->restore;

Puts the context in effect that was before the token was entered, and
returns true. Like leaving nested blocks, this also ends the tokens entered
after it that are still in effect: they return false when restored later.

Returns false, and restores nothing, if the token was restored before, or
if it was entered outside the block in effect (leaving that block restores
the context it began with, and would overwrite this one), or inside a
block that has been left (which restored the context before it). Blocks
are those of L</run>, L</bind>, L<Sentry::Scope/"use_scopes">,
L<Sentry::SDK/"with_scope"> and L<Sentry::SDK/"with_isolation_scope">,
e.g. a request a framework serves in a block of its own.

Tokens and contexts are plain data: a forked child restores its own copy,
as it does with C<local>.

=cut
