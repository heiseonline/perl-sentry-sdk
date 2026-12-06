package Sentry::Internal::Process;
use Sentry::Internal::Base;

use Sentry::Internal::Logger         qw(logger);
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

my $Pid = $$;

# Unlike the pid, never the same again within a family of processes: a
# grandchild may get the pid of an ancestor that ended, whose objects it
# inherited through its parent
my $Id = 1;

my $Resets = Sentry::Internal::Steps->new(kind => 'fork reset');
# Sentry::Internal::Process::Value; module state, made once per module, so held for
# good
my @Values;

# Returns whether the process was found forked just now: once per child
sub detect_fork ($class) {
  return !!0 if $Pid == $$;
  ($Pid, $Id) = ($$, $Id + 1);

  my $on_error = sub ($name, $error) {
    logger->error("After the fork, $name failed: $error", __PACKAGE__);
  };
  # Taken out first: a reset asking for a value builds the child's own
  my @inherited = map { [$_, $_->take_inherited] } @Values;
  $Resets->run($on_error);
  for my $taken (@inherited) {
    my ($value, @parents) = $taken->@*;
    next if !@parents;
    try_catch(sub { $value->let_go(@parents) },
      sub ($error) { $on_error->('a per-process value', $error) });
  }
  return !!1;
}

# Set by the die handler once an exception no eval catches ends the
# process: an unhandled one captured from then on crashed its session (see
# Sentry::Internal::Session). Never unset: the process does not survive it.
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

# $code runs in a forked child, see Sentry::Internal::Steps for the order
sub register_reset ($class, $priority, $name, $code) {
  $Resets->register($priority, $name, $code);
  return;
}

sub resets ($class) {
  return $Resets->names;
}

# A value of this process, built on first use; a forked child builds its
# own. $inherited (optional) is called in the child with the parent's
# value, e.g. to close its sockets.
sub per_process ($class, $build, $inherited = undef) {
  my $value = Sentry::Internal::Process::Value->new(
    build => $build,
    defined $inherited ? (inherited => $inherited) : (),
  );
  push @Values, $value;
  return $value;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Process - Internal: what a forked child inherits and lets go of

=head1 SYNOPSIS

  use Sentry::Internal::Process ();

  # Module state of this process
  my $Senders = Sentry::Internal::Process->per_process(sub { {} },
    sub ($inherited) { $_->close for values $inherited->%* });
  $Senders->get->{$key} //= ...;

  Sentry::Internal::Process->register_reset(Sentry::Internal::Process::RESET_RUNTIME,
    __PACKAGE__, sub { srand() });

  # Objects that belong to the process that made them
  my $owner = Sentry::Internal::Process->id;
  ...
  return if !Sentry::Internal::Process->owns($owner);

=head1 DESCRIPTION

Internal; for the SDK and its integrations, may change without notice.

A forked child inherits its parent's memory: its queued envelopes, open
connections, the socket of its sender process, the random seed, the
session and the trace. The child must neither send nor use them. Perl
has no hook that runs in a forked child (Python has
C<os.register_at_fork>), so the SDK notices the fork when it is next
used in the child: L</detect_fork> compares the pid, and on a new one lets
go of the per-process values and runs the resets, once, before the call
that noticed goes on. L</detect_fork>, L</id>, L</owns> and C<get> of a
per-process value detect a fork. Objects marked with L</id> (connections,
sessions, buffers, the trace) find out that they are the parent's when
they are used next.

=head1 CONSTANTS

The priorities of the resets: those of the lowest run first.

=over

=item C<RESET_RUNTIME> (100)

What the process knows about itself, e.g. the server whose requests it
serves, the random seed.

=item C<RESET_TELEMETRY> (200)

What it collected for sending, e.g. envelopes held back.

=back

The C<inherited> callbacks of per-process values (closing the parent's
sockets) run after the resets.

=head1 FUNCTIONS

=head2 detect_fork

  Sentry::Internal::Process->detect_fork;

Lets go of what the process inherited if it was forked since the last
call: per-process values are dropped, the resets run, then the
C<inherited> callbacks get the parent's values. Returns whether it did, i.e. true
once per forked child. A failing callback is logged; the others run
nevertheless.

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

Registers C<$code> to run in a forked child; see L</CONSTANTS> for the
priorities, L<Sentry::Internal::Steps> for the order. A reset of the same name is
replaced.

=head2 resets

The names of the resets, in the order they run.

=head2 per_process

  my $value = Sentry::Internal::Process->per_process($build, $inherited);

A L<Sentry::Internal::Process::Value>, for module state (it is held for good):
built with C<< $build->() >> when first asked for in a process. In a forked child, the parent's value is dropped, given
to C<< $inherited->($value) >> first if that is given.

=cut
