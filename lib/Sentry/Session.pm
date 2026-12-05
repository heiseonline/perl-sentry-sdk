package Sentry::Session;
use Sentry::Base -base;

use Exporter        qw(import);
use List::Util      qw(any);
use Sentry::Clock   ();
use Sentry::JSON    qw(true);
use Sentry::Process ();
use Sentry::Util    qw(rfc3339 uuid4);

# https://develop.sentry.dev/sdk/telemetry/sessions/

# Application mode: one session for the run of a program. Request mode: one
# per request, sent as counts per minute.
use constant { APPLICATION => 'application', REQUEST => 'request', };

use constant {
  OK       => 'ok',
  EXITED   => 'exited',
  CRASHED  => 'crashed',
  ABNORMAL => 'abnormal',
};

our @EXPORT_OK = qw(APPLICATION REQUEST OK EXITED CRASHED ABNORMAL);

use constant _SECONDS_PER_MINUTE => 60;
use constant _ERROR_LEVELS       => qw(error fatal);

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

# An error event counts: one with an exception (at any level, as in
# sentry-python), or one captured at level error or fatal, but no message
# (protocol version 1.7). Log records (logentry) are messages, too:
# sentry-python counts none without exception. An unhandled exception
# crashes the session. Pass message => 1 for events of capture_message.
sub record_event ($self, $event, %how) {
  return $self if $self->is_ended;

  my @exceptions = _exceptions($event);
  my $level      = $event->{level} // '';
  my $is_message = $how{message} || exists $event->{logentry};
  return $self
    if !@exceptions && ($is_message || !any { $level eq $_ } _ERROR_LEVELS);

  $self->set_user($event->{user}) if $event->{user};
  $self->errors($self->errors + 1);
  $self->status(CRASHED) if any { _is_unhandled($_) } @exceptions;
  return $self;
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

# Ends the session, as exited unless it crashed or $status says otherwise.
# A crash stays one and counts as error, unless the event of it was
# counted.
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
  return $self if $self->status eq CRASHED;

  $self->errors($self->errors + 1) if ($status // '') eq CRASHED;
  $self->status($status // EXITED);
  return $self;
}

# What the aggregates count the ended session as
sub outcome ($self) {
  my $status = $self->status;
  return $status   if $status eq CRASHED || $status eq ABNORMAL;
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
effect, crashes on an unhandled exception and ends as C<exited> otherwise.
See L<Sentry::SDK/"RELEASE HEALTH">.

=cut
