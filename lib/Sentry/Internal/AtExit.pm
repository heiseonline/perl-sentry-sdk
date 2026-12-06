package Sentry::Internal::AtExit;
use Sentry::Internal::Base;

use Exporter                  qw(import);
use Sentry::Internal::Logger  qw(logger);
use Sentry::Internal::Process ();
use Sentry::Internal::Runtime ();
use Sentry::Internal::Steps   ();

# What the SDK and its integrations do when the process exits normally, in
# one END block (Sentry::SDK's): perl runs END blocks in the reverse order
# of their compilation, which would depend on the order modules happen to
# be loaded in. The steps run by priority, the lowest first, those of the
# same priority in the order of their registration.

our @EXPORT_OK = qw(is_exiting);

use constant {

  # Requests the process still serves end (CGI, FastCGI): their
  # spans are sent with the rest
  END_REQUESTS => 100,

  # The session of the program ends, see Sentry::SDK->end_session
  END_SESSIONS => 200,

  # What is pending is sent, within shutdown_timeout
  FLUSH => 300,
};

my $Steps = Sentry::Internal::Steps->new(kind => 'exit step');

# Whether the steps run: the application has ended, its callbacks must not
# run anymore (e.g. those of an event loop the SDK runs to finish sending)
## no critic (Variables::ProhibitPackageVars)
our $Exiting = 0;
## use critic

# A step of the same name replaces the one registered before
sub register ($class, $priority, $name, $code) {
  $Steps->register($priority, $name, $code);
  return;
}

# The names of the steps, in the order they run
sub steps ($class) {
  return $Steps->names;
}

sub is_exiting () {
  return $Exiting;
}

# A failing step must neither keep the others from running nor change the
# exit status
sub run ($class) {
  # Restored when left; "local $? = $?" would end the process with 0, as
  # local resets $? before the copy is taken
  local $?;    ## no critic (Variables::RequireInitializationForLocalVars)

  # Before END blocks run, perl has undone the handlers a server set with
  # local (Mojo::Server::Prefork): the signal that stops the process
  # gracefully would kill it while it sends
  my @signals = Sentry::Internal::Runtime->graceful_stop_signals;
  local @SIG{@signals} = ('IGNORE') x @signals;
  local $Exiting = 1;                             ## no critic (Variables::ProhibitLocalVars)

  # Every process that exits runs the steps, also a forked child: each step
  # leaves what belongs to another process alone (see Sentry::Internal::Process)
  Sentry::Internal::Process->detect_fork;
  $Steps->run(
    sub ($name, $error) {
      logger->error("At exit, $name failed: $error");
    }
  );
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::AtExit - Internal: the SDK's steps when the process exits

=head1 SYNOPSIS

  use Sentry::Internal::AtExit ();

  Sentry::Internal::AtExit->register(Sentry::Internal::AtExit::END_REQUESTS,
    'My::Integration', sub { ... });

=head1 DESCRIPTION

Internal; for the SDK and its integrations, may change without notice. Runs
the steps registered for the end of the process from the C<END> block of
L<Sentry::SDK>, in a fixed order, instead of each module's C<END> block,
whose order depends on when the modules were loaded. A step that dies is logged; the others run
nevertheless, and the exit status stays as it was. While the steps run, the
signals that stop the process gracefully (see
L<Sentry::Internal::Runtime/"stops_gracefully_on">) are ignored.

A forked child that exits normally runs the steps, too, after the
resets of L<Sentry::Internal::Process>: its own requests end, and what it captured
is sent. What belongs to its parent (the parent's session, requests and
queued envelopes) is left to the parent.

=head1 PRIORITIES

Steps run by priority, the lowest first; steps of the same priority in the
order they were registered.

=over

=item C<END_REQUESTS> (100)

Requests the process still serves end, e.g. of a CGI script or of a
FastCGI loop left without C<Finish>. Their spans are sent with the
rest.

=item C<END_SESSIONS> (200)

The session of the program ends (see L<Sentry::SDK/"end_session">).

=item C<FLUSH> (300)

What is pending is sent within L<Sentry::SDK/"shutdown_timeout">.

=back

=head1 FUNCTIONS

=head2 register

  Sentry::Internal::AtExit->register($priority, $name, $code);

Registers C<$code> to run at exit with C<$priority>, an integer, under
C<$name>, a key such as the registering package; a step of the same name is
replaced.

=head2 steps

The names of the steps, in the order they run.

=head2 run

Runs the steps; called by the C<END> block of L<Sentry::SDK>.

=head2 is_exiting

Whether the steps run: callbacks of the application must not run anymore.

=cut
