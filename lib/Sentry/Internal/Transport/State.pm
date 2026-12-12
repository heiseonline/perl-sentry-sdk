package Sentry::Internal::Transport::State;
use Sentry::Internal::Base -base;

use List::Util                                 qw(max);
use Sentry::Internal::DataCategory             ();
use Sentry::Internal::Process                  ();
use Sentry::Internal::Transport::Backoff       ();
use Sentry::Internal::Transport::ClientReports ();
use Sentry::Internal::Transport::RateLimits    ();

# What the process knows about a Sentry project, per DSN: rate limits and
# discards are the DSN's (rate-limiting.mdx, client-reports.mdx). Shared by
# all protocols sending with it: clients created per request must not
# forget them. A forked child keeps the rate limits and backoff of
# its parent, but collects discards of its own: the parent reports its own.

has backoff        => sub { Sentry::Internal::Transport::Backoff->new };
has client_reports => sub { Sentry::Internal::Transport::ClientReports->new };
has rate_limits    => sub { Sentry::Internal::Transport::RateLimits->new };

# The logs in requests taken by a delivery and not yet done, e.g. pending
# in the background of Mojo::IOLoop
has pending_logs => 0;

# When client reports were sent last, by the monotonic clock; undef until
# then, so that the first envelope takes them along
has reported_at => undef;

# Set on creation: read lazily, a child would take the state for its own
has owner => sub { Sentry::Internal::Process->id };

# The warnings given (text => 1): some are worth once per process only
has _warned => sub { {} };

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->owner;
  return $self;
}

my %States;    # DSN => state of the process

Sentry::Internal::Process->register_reset(
  Sentry::Internal::Process::RESET_TELEMETRY,
  __PACKAGE__,
  sub {
    for my $dsn (keys %States) {
      my $parent = $States{$dsn};
      $States{$dsn}
        = __PACKAGE__->new(map { ($_ => $parent->$_) } qw(backoff rate_limits));
    }
  },
  tests => sub { %States = () }
);

# $dsn: a Sentry::DSN
sub for_dsn ($class, $dsn) {
  Sentry::Internal::Process->detect_fork;
  return $States{ $dsn->to_string } //= $class->new;
}

# Until when (monotonic) the process drops traces on its own: Sentry
# rate-limits transactions or spans (or everything), or could not be
# reached. Unlike the spec's "any rate limit", a limit of another category
# (e.g. logs) does not count: it would sample traces down that Sentry still
# takes. Spec: telemetry/traces/backpressure/#conditions
sub throttled_until ($self) {
  my $limits = $self->rate_limits;
  return max $limits->limited_until(
    Sentry::Internal::DataCategory::TRANSACTION),
    $limits->limited_until(Sentry::Internal::DataCategory::SPAN),
    $self->backoff->suspended_until;
}

# True the first time only, for each warning
sub is_first_warning ($self, $warning) {
  return !$self->_warned->{$warning}++;
}

# False for the state of a parent process in a forked child
sub is_current ($self) {
  return Sentry::Internal::Process->owns($self->owner);
}

# TODO: goes once t/lib/Local/SenderProcess.pm, which the change of the
# sender's protocol rewrites, calls Sentry::Internal::Process->reset_for_tests
sub reset_all ($class) {
  Sentry::Internal::Process->reset_for_tests;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::State - Internal: what the process knows about a Sentry server

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Rate
limits, backoff and client reports per DSN, shared by all transports
sending there, so that clients created per request do not forget them. A
forked child keeps the rate limits and backoff of its parent, but counts
its own discards.

=cut
