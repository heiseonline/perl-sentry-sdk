package Sentry::Internal::Process;
use Sentry::Internal::Base;

use Carp                             qw(croak);
use List::Util                       qw(any);
use Sentry::Internal::Process::Value ();
use Sentry::Internal::Steps          ();
use Sentry::Internal::Try            qw(try_catch);

# The life of the process the SDK runs in, as far as forks are concerned.
# A forked child (a prefork or FastCGI worker, a job) inherits the memory
# of its parent: the parent's queues, connections, sockets and random seed,
# which the child must neither use nor send. Perl has no hook for fork like
# Python's os.register_at_fork, and the forks of servers written in C
# (mod_perl, FCGI::ProcManager's XS) would bypass a wrapped CORE::fork
# anyway; the first call of the SDK in the child notices the new pid and
# lets go of what belongs to the parent then, before anything uses it.

# The order in which a child forgets what it inherited: first what the
# process knows about itself, then what it collected. The parent's
# connections and sockets (per-process values) are let go of last.
use constant { RESET_RUNTIME => 100, RESET_TELEMETRY => 200, };

# Unlike those, test resets run in no child: they forget what the program
# learned, which a forked child keeps (rate limits, installed
# integrations), first what was installed, then the warnings given. Then
# modules do again what they did as they loaded: they stay loaded.
use constant {
  RESET_INSTALLED => 300,
  RESET_LOADED    => 350,
  RESET_WARNINGS  => 400,
};

my $Pid = $$;

# Unlike the pid, never the same again within a family of processes: a
# grandchild may get the pid of an ancestor that ended, whose objects it
# inherited through its parent
my $Id = 1;

# The registry of the module state: the resets of a forked child, which
# reset_for_tests runs, too, with the test resets, and the per-process
# values (Sentry::Internal::Process::Value), made once per module, so held
# for good
my $Resets      = Sentry::Internal::Steps->new(kind => 'fork reset');
my $Test_resets = Sentry::Internal::Steps->new(kind => 'test reset');
my @Values;

# Returns whether the process was found forked just now: once per child
sub detect_fork ($class) {
  return !!0 if $Pid == $$;
  ($Pid, $Id) = ($$, $Id + 1);
  _forget($Resets, 'After the fork');
  return !!1;
}

# Forgets the module state of the program, as if it had just started: what
# a forked child forgets, and what it keeps. Lets go of the per-process
# values as a child lets go of those it inherited (e.g. ends the sender
# processes).
sub reset_for_tests ($class) {
  $class->detect_fork;
  _forget($Test_resets, 'Resetting for tests');
  return;
}

sub _forget ($resets, $when) {
  my $on_error = sub ($name, $error) {
    # Not loaded with this module: the logger's state is in the registry
    require Sentry::Internal::Logger;
    Sentry::Internal::Logger::logger()
      ->error("$when, $name failed: $error", __PACKAGE__);
  };
  # Taken out first: a reset asking for a value builds the process's own
  my @dropped = map { [$_, $_->take] } @Values;
  $resets->run($on_error);
  for my $taken (@dropped) {
    my ($value, @dropped_value) = $taken->@*;
    next if !@dropped_value;
    try_catch(sub { $value->release(@dropped_value) },
      sub ($error) { $on_error->('a per-process value', $error) });
  }
  return;
}

# Set by the die handler once an exception no eval catches ends the
# process: an unhandled one captured from then on crashed its session (see
# Sentry::Internal::ReleaseHealth::Session). Never unset: the process does not survive it.
my $Dying = !!0;

sub dies ($class) {
  $Dying = !!1;
  return;
}

sub is_dying ($class) {
  return $Dying;
}

# What objects belonging to this process are marked with (see owns)
sub id ($class) {
  $class->detect_fork;
  return $Id;
}

# Whether the object marked with $id (see id) belongs to this process,
# not to the parent it was forked from
sub owns ($class, $id) {
  return defined $id && $id == $class->id;
}

# $code runs in a forked child and, unless tests => $other replaces it
# there, in reset_for_tests: a child starts with what it inherited, a
# test as the program started. See Sentry::Internal::Steps for the order.
sub register_reset ($class, $priority, $name, $code, %how) {
  my $for_tests = delete $how{tests} // $code;
  croak 'Unknown arguments of register_reset: ' . join ', ', sort keys %how
    if %how;
  _croak_if_taken($Test_resets, $name) if !_has($Resets, $name);
  $Resets->register($priority, $name, $code);
  $Test_resets->register($priority, $name, $for_tests);
  return;
}

# $code forgets state a forked child keeps: only reset_for_tests runs it
sub register_test_reset ($class, $priority, $name, $code) {
  _croak_if_taken($Resets, $name);
  $Test_resets->register($priority, $name, $code);
  return;
}

# Names are unique across both kinds: one would silently take the other's
# place in reset_for_tests
sub _croak_if_taken ($steps, $name) {
  croak "A reset named $name is registered already" if _has($steps, $name);
  return;
}

sub _has ($steps, $name) {
  return any { $_ eq $name } $steps->names;
}

sub resets ($class) {
  return $Resets->names;
}

sub test_resets ($class) {
  return $Test_resets->names;
}

# A value of this process, built on first use; a forked child builds its
# own. $let_go (optional) is called with a value dropped: in a forked child
# with the parent's, e.g. to close its sockets, in reset_for_tests with the
# process's own.
sub per_process ($class, $build, $let_go = undef) {
  my $value = Sentry::Internal::Process::Value->new(
    build => $build,
    defined $let_go ? (let_go => $let_go) : (),
  );
  push @Values, $value;
  return $value;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Process - Internal: the module state, what a forked child lets go of

=head1 SYNOPSIS

  use Sentry::Internal::Process ();

  # Module state of this process
  my $Senders = Sentry::Internal::Process->per_process(sub { {} },
    sub ($senders) { $_->detach for values $senders->%* });
  $Senders->get->{$key} //= ...;

  my $Server;
  Sentry::Internal::Process->register_reset(
    Sentry::Internal::Process::RESET_RUNTIME,
    __PACKAGE__, sub { undef $Server });

  # Kept by a forked child
  my %Warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    __PACKAGE__, sub { %Warned = () });

  # Objects that belong to the process that made them
  my $owner = Sentry::Internal::Process->id;
  ...
  return if !Sentry::Internal::Process->owns($owner);

  # Tests
  Sentry::Internal::Process->reset_for_tests;

=head1 DESCRIPTION

Internal; for the SDK and its integrations, may change without notice.

The registry of the SDK's module state: every file-scope variable that code
assigns to is a per-process value or reset by a reset registered here
(F<xt/author/module-state.t> checks it), so that one call,
L</reset_for_tests>, gives a test the state of a program that just started,
and a forked child forgets what it must by the same means.

A forked child inherits its parent's memory: its queued envelopes, open
connections, the socket of its sender process, the random seed, the session
and the trace. The child must neither send nor use them. Perl has no hook
that runs in a forked child, so the SDK notices the fork when it is next
used in the child: L</detect_fork> compares the pid, and on a new one lets
go of the per-process values and runs the resets, once, before the call
that noticed goes on. L</detect_fork>, L</id>, L</owns> and C<get> of a
per-process value detect a fork. Objects marked with L</id> (connections,
sessions, buffers, the trace) find out that they are the parent's when they
are used next.

=head1 CONSTANTS

The priorities of the resets: those of the lowest run first.

=over

=item C<RESET_RUNTIME> (100)

What the process knows about itself, e.g. the server whose requests it
serves, the random seed.

=item C<RESET_TELEMETRY> (200)

What it collected for sending, e.g. envelopes held back.

=item C<RESET_INSTALLED> (300)

Of test resets: what the program installed, e.g. integrations and their
patches.

=item C<RESET_LOADED> (350)

Of test resets: what modules installed as they loaded, installed again
(they stay loaded), e.g. by L<CGI::Application::Plugin::Sentry>.

=item C<RESET_WARNINGS> (400)

Of test resets: what the program warned about once.

=back

The per-process values are let go of after the resets.

=head1 FUNCTIONS

=head2 detect_fork

  Sentry::Internal::Process->detect_fork;

Lets go of what the process inherited if it was forked since the last
call: per-process values are dropped, the resets run, then the
C<let_go> callbacks get the parent's values. Returns whether it did, i.e. true
once per forked child. A failing callback is logged; the others run
nevertheless.

=head2 reset_for_tests

  Sentry::Internal::Process->reset_for_tests;

For tests: forgets the module state, as if the program had just started
(not the scopes, which C<init> and C<< Sentry::Scope->reset_scopes >>
replace).
As in a forked child, but the test resets run, too, and the C<let_go>
callbacks get the values of this process. Integrations are installed again
by the next C<init>.

=head2 id

An integer that marks objects as belonging to this process, see L</owns>.
It grows with every fork the SDK notices along a line of descent, so,
unlike the pid, it does not come back in a grandchild that got the pid of
an ancestor (as long as the child in between used the SDK). Siblings may
share it: they share no objects made after the fork.

=head2 owns

  Sentry::Internal::Process->owns($id);

Whether C<$id>, an L</id> taken earlier, is that of this process rather
than of the parent it was forked from. False for C<undef>.

=head2 register_reset

  Sentry::Internal::Process->register_reset($priority, $name, $code);

  Sentry::Internal::Process->register_reset($priority, $name, $code,
    tests => $for_tests);

Registers C<$code> to run in a forked child and, unless C<tests> gives
other code for that, in L</reset_for_tests>; see L</CONSTANTS> for the
priorities, L<Sentry::Internal::Steps> for the order. A reset of the same
name is replaced; a test reset of the name croaks.

=head2 register_test_reset

  Sentry::Internal::Process->register_test_reset($priority, $name, $code);

Registers C<$code> to forget state that a forked child keeps, e.g. rate
limits or installed integrations: only L</reset_for_tests> runs it. Croaks
on the name of a fork reset.

=head2 resets, test_resets

The names of the resets a forked child runs, and of those
L</reset_for_tests> runs, in the order they run.

=head2 per_process

  my $value = Sentry::Internal::Process->per_process($build, $let_go);

A L<Sentry::Internal::Process::Value>, for module state (it is held for
good): built with C<< $build->() >> when first asked for in a process. In a
forked child, the parent's value is dropped, given to C<< $let_go->($value) >>
first if that is given; L</reset_for_tests> drops the process's own the
same way.

=cut
