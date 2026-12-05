package Sentry::AtExit;
use Sentry::Base;

use Carp            qw(croak);
use Exporter        qw(import);
use Sentry::Logger  qw(logger);
use Sentry::Runtime ();
use Sentry::Try     qw(try_catch);

# What the SDK and its integrations do when the process exits normally, in
# one END block (Sentry::SDK's): perl runs END blocks in the reverse order
# of their compilation, which would depend on the order modules happen to
# be loaded in. The steps run by priority, the lowest first, those of the
# same priority in the order of their registration.

our @EXPORT_OK = qw(is_exiting);

use constant {

  # Requests the process still serves end (CGI, FastCGI): their
  # transactions are sent with the rest
  END_REQUESTS => 100,

  # The session of the program ends, see Sentry::SDK->end_session
  END_SESSIONS => 200,

  # What is pending is sent, within shutdown_timeout
  FLUSH => 300,
};

my @Steps;    # [priority, name, code], in the order they run

# Whether the steps run: the application has ended, its callbacks must not
# run anymore (e.g. those of an event loop the SDK runs to finish sending)
## no critic (Variables::ProhibitPackageVars)
our $Exiting = 0;
## use critic

# A step of the same name replaces the one registered before
sub register ($class, $priority, $name, $code) {
  croak "The priority of the exit step $name is no integer"
    if !defined $priority || $priority !~ /\A-?\d+\z/;
  croak "The exit step $name is no code reference" if ref $code ne 'CODE';

  my @kept = grep { $_->[1] ne $name } @Steps;
  my $at   = grep { $_->[0] <= $priority } @kept;
  splice @kept, $at, 0, [$priority, $name, $code];
  @Steps = @kept;
  return;
}

# The names of the steps, in the order they run
sub steps ($class) {
  return map { $_->[1] } @Steps;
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
  my @signals = Sentry::Runtime->graceful_stop_signals;
  local @SIG{@signals} = ('IGNORE') x @signals;
  local $Exiting = 1;                             ## no critic (Variables::ProhibitLocalVars)

  for my $step (@Steps) {
    my (undef, $name, $code) = $step->@*;
    try_catch($code,
      sub ($error) { logger->error("At exit, $name failed: $error") });
  }
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::AtExit - Internal: the SDK's steps when the process exits

=head1 SYNOPSIS

  use Sentry::AtExit ();

  Sentry::AtExit->register(Sentry::AtExit::END_REQUESTS,
    'My::Integration', sub { ... });

=head1 DESCRIPTION

Internal; for the SDK and its integrations, may change without notice. Runs
the steps registered for the end of the process from the C<END> block of
L<Sentry::SDK>, in a fixed order, instead of each module's C<END> block,
whose order depends on when the modules were loaded. A step that dies is logged; the others run
nevertheless, and the exit status stays as it was. While the steps run, the
signals that stop the process gracefully (see
L<Sentry::Runtime/"stops_gracefully_on">) are ignored.

=head1 PRIORITIES

Steps run by priority, the lowest first; steps of the same priority in the
order they were registered.

=over

=item C<END_REQUESTS> (100)

Requests the process still serves end, e.g. of a CGI script or of a
FastCGI loop left without C<Finish>. Their transactions are sent with the
rest.

=item C<END_SESSIONS> (200)

The session of the program ends (see L<Sentry::SDK/"end_session">).

=item C<FLUSH> (300)

What is pending is sent within L<Sentry::SDK/"shutdown_timeout">.

=back

=head1 FUNCTIONS

=head2 register

  Sentry::AtExit->register($priority, $name, $code);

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
