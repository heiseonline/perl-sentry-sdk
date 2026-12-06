package Sentry::Test::Clock;
use Sentry::Internal::Base;

use Carp                    qw(croak);
use Sentry::Internal::Clock ();
use Sentry::Scope           ();
use Sentry::Internal::Value qw(is_finite_number);

sub freeze ($class, $epoch = Sentry::Internal::Clock::now()) {

  # Freed at once, it would unfreeze before the test ran
  croak 'Keep the clock freeze returns: freed, it unfreezes'
    if !defined wantarray;
  croak "freeze needs epoch seconds, not '@{[ $epoch // 'undef' ]}'"
    if !is_finite_number($epoch);

  croak 'The clock is frozen already' if Sentry::Internal::Clock::source();

  # Monotonic from 0: durations are the sum of the advances, without the
  # rounding a large real reading would add (59.9 + 0.1 would miss 60)
  my $self = bless { now => 0+ $epoch, monotonic => 0 }, $class;
  Sentry::Internal::Clock::use_source($self);
  return $self;
}

sub now       ($self) { $self->{now} }
sub monotonic ($self) { $self->{monotonic} }

sub advance ($self, $seconds) {
  croak
    "advance needs a number of seconds of at least 0, not '@{[ $seconds // 'undef' ]}'"
    if !is_finite_number($seconds) || $seconds < 0;
  $self->{now}       += $seconds;
  $self->{monotonic} += $seconds;
  return $self;
}

# What setting the system's time does, e.g. NTP stepping it: the wall clock
# jumps, also back, the monotonic one goes on
sub set_wall_clock ($self, $epoch) {
  croak "set_wall_clock needs epoch seconds, not '@{[ $epoch // 'undef' ]}'"
    if !is_finite_number($epoch);
  $self->{now} = 0+ $epoch;
  return $self;
}

# What a server's loop does between requests: the client sends what has
# waited long enough. Returns whether anything was due.
sub run_due ($self) {
  return Sentry::Scope->get_client->send_due;
}

sub unfreeze ($self) {
  Sentry::Internal::Clock::use_source(undef) if $self->is_frozen;
  return;
}

sub is_frozen ($self) {
  my $source = Sentry::Internal::Clock::source();
  return !!($source && $source == $self);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Test::Clock - Stops the SDK's time in tests, and moves it on

=head1 SYNOPSIS

  use Sentry::Test;
  use Sentry::Test::Clock;

  my $clock  = Sentry::Test::Clock->freeze(1_767_225_600);
  my $sentry = Sentry::Test->start({ enable_logs => 1 });

  Sentry::SDK->logger->info('started');
  $clock->run_due;              # nothing: logs wait 5 seconds for more
  is_deeply $sentry->logs, [];

  $clock->advance(5)->run_due;
  is $sentry->logs->[0]{timestamp}, 1_767_225_600;

  $clock->unfreeze;             # or let $clock go out of scope

=head1 DESCRIPTION

Fake timers for the SDK: while frozen, the SDK's time stands still where
L</freeze> put it and moves only by L</advance>. Timestamps and durations
are exactly what the test made them, so tests compare whole events, and
what waits for a time (batches of logs, metrics and sessions) gets due when
the test says so, without sleeping.

The frozen time is that of the timestamps of what the SDK sends (events,
spans, breadcrumbs, logs, metrics, sessions, client reports, envelopes), of durations (spans, sessions, check-ins), of when
batches are due, of how long the SDK keeps to the rate limits Sentry
announced and to its backoff after network errors, and of when an idle
connection is closed. Deadlines keep running (how long a flush, the exit
or a request to Sentry may take): a frozen clock must not make the
application wait for good. So do the SDK's own throttles (repeated
warnings, local variables of at most 200 exceptions per second, restarts
of the sender process) and the application's own time.

The frozen monotonic clock starts at 0, so what the SDK began timing
before (the program's session, a rate limit, when client reports were
sent last) lies far in its future: a session would last less than
nothing, a rate limit for good. Freeze before L<Sentry::Test/"start">,
which begins the program's session.

One clock at a time, for the whole process. Processes forked while it is
frozen keep their copy of the frozen time. It unfreezes when the object
L</freeze> returned is freed, at the latest at the end of the test, or
with L</unfreeze>.

=head1 METHODS

=head2 freeze

  my $clock = Sentry::Test::Clock->freeze;                   # now
  my $clock = Sentry::Test::Clock->freeze(1_767_225_600);    # epoch seconds

Stops the SDK's time at the given epoch seconds, by default at the current
time, and returns the clock. Dies if the clock is frozen already, and in
void context: the clock would unfreeze at once.

=head2 advance

  $clock->advance(2.5);
  $clock->advance(60)->run_due;

Moves the time on by the given seconds (0 or more; time never goes back).
Returns the clock.

=head2 set_wall_clock

  $clock->set_wall_clock(1_767_222_000);    # an hour back

Sets the wall clock alone, as setting the system's time does (NTP, an
administrator): timestamps jump, also back; durations, measured with the
monotonic clock, do not. Returns the clock.

=head2 run_due

  my $sent = $clock->run_due;

Lets the client send what is due, as servers do between requests (see
L<Sentry::Client/"send_due">): logs and metrics
L<Sentry::SDK/"batch_flush_interval"> seconds (default 5) after the first
of a batch, ended sessions after 60 seconds. Returns whether anything was
due.

=head2 now

The frozen wall clock time, in epoch seconds.

=head2 monotonic

The frozen monotonic time, which durations and deadlines are measured
with: the seconds advanced since L</freeze>. Durations are exact (as exact
as the sum of the advances). Batches collected before L</freeze> wait
until the clock is unfrozen.

=head2 is_frozen

Whether this clock is still the SDK's.

=head2 unfreeze

  $clock->unfreeze;

Lets the SDK's time run again.

=head1 SEE ALSO

L<Sentry::Test>, L<Sentry::Test::Ids>

=cut
