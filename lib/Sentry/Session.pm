package Sentry::Session;
use Sentry::Base -base;

use Exporter         qw(import);
use List::Util       qw(any);
use Sentry::Clock    ();
use Sentry::JSON     qw(true);
use Sentry::Process  ();
use Sentry::Severity ();
use Sentry::Util     qw(rfc3339 uuid4);

# https://develop.sentry.dev/sdk/telemetry/sessions/

# Application mode: one session for the run of a program. Request mode: one
# per request, sent as counts per minute.
use constant { APPLICATION => 'application', REQUEST => 'request', };

# Unhandled: an error nothing caught, after which the request or program
# went on (or ended as it would have). Crashed: the process ended by it.
use constant {
  OK        => 'ok',
  EXITED    => 'exited',
  UNHANDLED => 'unhandled',
  CRASHED   => 'crashed',
  ABNORMAL  => 'abnormal',
};

our @EXPORT_OK = qw(APPLICATION REQUEST OK EXITED UNHANDLED CRASHED ABNORMAL);

use constant _SECONDS_PER_MINUTE => 60;
use constant _ERROR_LEVEL        => Sentry::Severity->Error;
use constant _ERROR_LEVELS       => (_ERROR_LEVEL, Sentry::Severity->Fatal);

has mode        => APPLICATION;
has release     => undef;
has environment => undef;
has sid         => undef;
has started     => undef;         # epoch
has ended       => undef;         # epoch
has duration    => undef;         # seconds, once ended
has status      => OK;
has errors      => 0;
has did         => undef;         # the user, see set_user
has owner       => undef;         # the process, see Sentry::Process->id

# When it started by the monotonic clock: setting the system's time while
# it runs must not change its duration
has _started_at => undef;

# %args: mode, release, environment, user (of the scope starting it)
sub start ($class, %args) {
  my $user = delete $args{user};
  my $self = $class->new(
    %args,
    sid         => _uuid(uuid4('session')),
    started     => Sentry::Clock::now(),
    _started_at => Sentry::Clock::monotonic(),
    owner       => Sentry::Process->id,
  );
  $self->set_user($user) if $user;
  return $self;
}

# 8-4-4-4-12, as the official SDKs write the session id
sub _uuid ($hex) {
  return join '-', unpack 'A8 A4 A4 A4 A12', $hex;
}

sub is_ended ($self) {
  return defined $self->ended;
}

# A forked child inherits the session of its parent, which the parent ends
sub belongs_to_this_process ($self) {
  return Sentry::Process->owns($self->owner);
}

# Like sentry-python, also without send_default_pii: the user's id, else
# the name, else the email address (sentry-python takes it before the name)
sub set_user ($self, $user) {
  return $self if $self->is_ended || ref $user ne 'HASH';
  my ($did)
    = grep { defined && length } map { $user->{$_} } qw(id username email);
  $self->did("$did") if defined $did;
  return $self;
}

# Every event names the user (protocol: session updates). One at level
# error or fatal counts as error (protocol 1.7), unless it is a message:
# one of capture_message (pass message => 1) or a log record (logentry),
# unless it carries an exception. An unhandled exception ends the session
# as unhandled, or as crashed while the process dies of it: the crash
# itself is an error, whatever its level.
sub record_event ($self, $event, %how) {
  return $self                    if $self->is_ended;
  $self->set_user($event->{user}) if $event->{user};

  my @exceptions = _exceptions($event);
  my $unhandled  = any { _is_unhandled($_) } @exceptions;
  return $self->_crash if $unhandled && Sentry::Process->is_dying;

  # Sentry's default for events without level
  my $level = $event->{level} // _ERROR_LEVEL;
  return $self if !any { $level eq $_ } _ERROR_LEVELS;
  return $self if !@exceptions && ($how{message} || exists $event->{logentry});

  $self->errors($self->errors + 1);
  $self->status(UNHANDLED) if $unhandled && $self->status eq OK;
  return $self;
}

# Counted once
sub _crash ($self) {
  return $self if $self->status eq CRASHED;
  return $self->errors($self->errors + 1)->status(CRASHED);
}

sub _exceptions ($event) {
  my $exception = $event->{exception};
  my $values    = ref $exception eq 'HASH' && $exception->{values};
  return ref $values eq 'ARRAY' ? grep { ref eq 'HASH' } $values->@* : ();
}

# Not handled only if the mechanism says so
sub _is_unhandled ($exception) {
  my $mechanism = $exception->{mechanism};
  return
       ref $mechanism eq 'HASH'
    && defined $mechanism->{handled}
    && !$mechanism->{handled};
}

# Ends the session, as exited unless an unhandled error ended it already
# or $status says otherwise: crashed (e.g. the process dies of an exception
# no event reported) also after an unhandled error.
sub end ($self, $status = undef) {
  return $self if $self->is_ended;
  my $started_at = $self->_started_at;
  my $duration
    = defined $started_at
    ? Sentry::Clock::monotonic() - $started_at
    : Sentry::Clock::now() - $self->started;

  # Like the end of a span: what the duration says, not what the wall clock
  # shows by then
  $self->duration($duration)->ended($self->started + $duration);
  return $self->_crash if ($status // '') eq CRASHED;
  $self->status($status // EXITED) if $self->status eq OK;
  return $self;
}

# What the aggregates count the ended session as
sub outcome ($self) {
  my $status = $self->status;
  return $status if any { $status eq $_ } CRASHED, UNHANDLED, ABNORMAL;
  return 'errored' if $self->errors;
  return EXITED;
}

# The aggregates count sessions per minute they started in
sub started_minute ($self) {
  my $started = int $self->started;
  return rfc3339($started - $started % _SECONDS_PER_MINUTE);
}

# Release and environment, which group sessions
sub attributes ($self) {
  return { map { defined $self->$_ ? ($_ => $self->$_) : () }
      qw(release environment) };
}

# The session item: the only update of the session, sent once it ended
sub to_payload ($self) {
  my $now = $self->ended // Sentry::Clock::now();
  return {
    sid       => $self->sid,
    init      => true,
    started   => rfc3339($self->started),
    timestamp => rfc3339($now),
    status    => $self->status,
    $self->errors      ? (errors   => $self->errors +0) : (),
    defined $self->did ? (did      => $self->did)       : (),
    $self->is_ended    ? (duration => $self->duration)  : (),
    attrs => $self->attributes,
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Session - Internal: a session of release health

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<session|https://develop.sentry.dev/sdk/telemetry/sessions/> of the
release health of a release: of a program run (application mode) or of a
request (request mode). It counts the errors captured while it is in
effect and ends as C<unhandled> after an unhandled exception, as
C<crashed> if the process died of one, and as C<exited> otherwise.
See L<Sentry::SDK/"RELEASE HEALTH">.

=cut
