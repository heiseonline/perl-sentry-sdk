package Sentry::Internal::ReleaseHealth::Session;
use Sentry::Internal::Base -base;

use Exporter                      qw(import);
use List::Util                    qw(any);
use Sentry::Internal::Clock       ();
use Sentry::Internal::Id::Session ();
use Sentry::Internal::JSON        qw(true);
use Sentry::Internal::Process     ();
use Sentry::Internal::Runtime     ();
use Sentry::Severity              ();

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
use constant _MS_PER_SECOND      => 1000;
use constant _ERROR_LEVEL        => Sentry::Severity::ERROR;
use constant _ERROR_LEVELS       => (_ERROR_LEVEL, Sentry::Severity::FATAL);

has mode        => APPLICATION;
has release     => undef;
has environment => undef;
has sid         => undef;
has started     => undef;       # epoch
has ended       => undef;       # epoch
has duration    => undef;       # seconds, once ended
has status      => OK;
has errors      => 0;
has did         => undef;       # the user, see set_user
has owner       => undef;       # the process, see Sentry::Internal::Process->id

# When it started by the monotonic clock: setting the system's time while
# it runs must not change its duration
has _started_at => undef;

# Whether an update went out: only the first is init, and did no longer
# changes (Spec: telemetry/sessions/#attribute-immutability)
has _sent => !!0;

# Whether it changed since; a new session has its start to tell
has _changed => !!1;

# A user known only after the first update: the session starts anew with
# it (Spec: telemetry/sessions/#attribute-immutability)
has _next_did => undef;

has _last_seq => 0;

# %args: mode, release, environment, user (of the scope starting it)
sub start ($class, %args) {
  my $user = delete $args{user};
  my $self = $class->new(
    %args,
    sid         => Sentry::Internal::Id::Session->generate->to_uuid,
    started     => Sentry::Internal::Clock::now(),
    _started_at => Sentry::Internal::Clock::monotonic(),
    owner       => Sentry::Internal::Process->id,
  );
  $self->set_user($user) if $user;
  return $self;
}

sub is_ended ($self) {
  return defined $self->ended;
}

# A forked child inherits the session of its parent, which the parent ends
sub belongs_to_this_process ($self) {
  return Sentry::Internal::Process->owns($self->owner);
}

# The distinct id, also without send_default_pii: the user's id, else the
# name, else the email address
# Spec: telemetry/sessions/#session-update-payload
sub set_user ($self, $user) {
  return $self if $self->is_ended || ref $user ne 'HASH';
  my ($did)
    = grep { defined && length } map { $user->{$_} } qw(id username email);
  return $self if !defined $did || ($self->did // '') eq $did;
  return $self->_next_did("$did") if $self->_sent;
  return $self->did("$did")->_changed(!!1);
}

# Whether it should end and go on as a new session: it is older than
# $max_age seconds, or its user became known after its first update
sub wants_renewal ($self, $max_age) {
  return !$self->is_ended
    && (defined $self->_next_did || $self->age >= $max_age);
}

# Every event (a Sentry::Internal::Event::Error) names the user (protocol: session
# updates). One at level error or fatal counts as error, unless
# capture_message captured it (pass message => 1), also with an exception,
# see https://develop.sentry.dev/sdk/telemetry/sessions/#error-counting.
# An unhandled exception ends the session as unhandled, or as crashed while
# the process dies of it: the crash itself is an error, whatever its level.
sub record_event ($self, $event, %how) {
  return $self if $self->is_ended;
  my $user = $event->user;
  $self->set_user($user) if $user;

  my $unhandled = $event->is_unhandled;
  return $self->_crash if $unhandled && Sentry::Internal::Process->is_dying;

  # Sentry's default for events without level
  my $level = $event->level // _ERROR_LEVEL;
  return $self if $how{message} || !any { $level eq $_ } _ERROR_LEVELS;

  $self->errors($self->errors + 1)->_changed(!!1);
  $self->status(UNHANDLED) if $unhandled && $self->status eq OK;
  return $self;
}

# Counted once
sub _crash ($self) {
  return $self if $self->status eq CRASHED;
  return $self->errors($self->errors + 1)->status(CRASHED)->_changed(!!1);
}

# What a renewed session keeps besides the user
use constant _RENEWED => qw(mode release environment);

# Seconds since it started
sub age ($self) {
  my $started_at = $self->_started_at;
  return
    defined $started_at
    ? Sentry::Internal::Clock::monotonic() - $started_at
    : Sentry::Internal::Clock::now() - $self->started;
}

# Ends the session, as exited unless an unhandled error ended it already
# or $status says otherwise: crashed (e.g. the process dies of an exception
# no event reported) also after an unhandled error.
sub end ($self, $status = undef) {
  return $self if $self->is_ended;
  my $duration = $self->age;

  # Like the end of a span: what the duration says, not what the wall clock
  # shows by then
  $self->duration($duration)->ended($self->started + $duration)->_changed(!!1);
  return $self->_crash if ($status // '') eq CRASHED;
  $self->status($status // EXITED) if $self->status eq OK;
  return $self;
}

# Ends it as exited and goes on as a new session of the same program, user,
# release and environment: scopes holding it count into the new one.
# Returns the ended one.
sub renew ($self) {
  my $ended = ref($self)->new(%$self)->end;
  my $did   = $self->_next_did // $self->did;
  %$self = %{ ref($self)->start(map { ($_ => $self->$_) } _RENEWED) };
  $self->did($did);
  return $ended;
}

# A program serving requests has no session of its own, see
# https://develop.sentry.dev/sdk/telemetry/sessions/#session-modes; a
# forked child leaves that of its parent to the parent
sub may_be_sent ($self) {
  return !!0 if !$self->belongs_to_this_process;

  # One whose start went out ends as well
  return
       $self->_sent
    || $self->mode ne APPLICATION
    || !Sentry::Internal::Runtime->is_web_application;
}

# Whether its start went out
sub is_sent ($self) {
  return $self->_sent;
}

# The payload of the update to send if it changed since the last one, else
# undef. Sessions are updated by their whole state, see
# https://develop.sentry.dev/sdk/telemetry/sessions/#session-lifecycle.
sub take_update ($self) {
  return undef if !$self->_changed;
  my $payload = $self->to_payload;
  $self->_sent(!!1)->_changed(!!0);
  return $payload;
}

# Ordered also within a millisecond, and if the system's time goes back
sub _next_seq ($self) {
  my $now = int(Sentry::Internal::Clock::now() * _MS_PER_SECOND);
  my $seq = $now > $self->_last_seq ? $now : $self->_last_seq + 1;
  $self->_last_seq($seq);
  return $seq;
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
  return Sentry::Internal::Clock::rfc3339(
    $started - $started % _SECONDS_PER_MINUTE);
}

# Release and environment, which group sessions
sub attributes ($self) {
  return { map { defined $self->$_ ? ($_ => $self->$_) : () }
      qw(release environment) };
}

# The session item of its state: the first update is init, the later ones
# are ordered by seq (the time in milliseconds), as retries may deliver
# them out of order
sub to_payload ($self) {
  my $now = $self->ended // Sentry::Internal::Clock::now();
  return {
    sid => $self->sid,
    $self->_sent ? (seq => $self->_next_seq) : (init => true),
    started   => Sentry::Internal::Clock::rfc3339($self->started),
    timestamp => Sentry::Internal::Clock::rfc3339($now),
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

Sentry::Internal::ReleaseHealth::Session - Internal: a session of release health

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<session|https://develop.sentry.dev/sdk/telemetry/sessions/> of the
release health of a release: of a program run (application mode) or of a
request (request mode). It counts the errors captured while it is in
effect and ends as C<unhandled> after an unhandled exception, as
C<crashed> if the process died of one, and as C<exited> otherwise.
C<take_update> gives its state if it changed since the last update sent;
C<renew> ends it and goes on as a new one. See L<Sentry::SDK/"RELEASE HEALTH">.

=cut
