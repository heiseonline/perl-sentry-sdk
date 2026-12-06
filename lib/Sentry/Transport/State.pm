package Sentry::Transport::State;
use Sentry::Base -base;

use List::Util                       qw(max);
use Sentry::Clock                    ();
use Sentry::Process                  ();
use Sentry::Transport::Backoff       ();
use Sentry::Transport::ClientReports ();
use Sentry::Transport::RateLimits    ();

# What the process knows about a Sentry project, per DSN: rate limits and
# discards are the DSN's (rate-limiting.mdx, client-reports.mdx). Shared by
# all protocols sending with it: clients created per request must not
# forget them. A forked child keeps the rate limits and backoff of
# its parent, but collects discards of its own: the parent reports its own.

has backoff        => sub { Sentry::Transport::Backoff->new };
has client_reports => sub { Sentry::Transport::ClientReports->new };
has rate_limits    => sub { Sentry::Transport::RateLimits->new };

# The logs in requests taken by a delivery and not yet done, e.g. pending
# in the background of Mojo::IOLoop
has pending_logs => 0;

# When client reports were sent last, by the monotonic clock
has reported_at => sub { Sentry::Clock::monotonic() };

# Set on creation: read lazily, a child would take the state for its own
has owner => sub { Sentry::Process->id };

# The warnings given (text => 1): some are worth once per process only
has _warned => sub { {} };

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->$_ for qw(owner reported_at);
  return $self;
}

my %States;    # DSN => state of the process

Sentry::Process->register_reset(
  Sentry::Process::RESET_TELEMETRY,
  __PACKAGE__,
  sub {
    for my $dsn (keys %States) {
      my $parent = $States{$dsn};
      $States{$dsn}
        = __PACKAGE__->new(map { ($_ => $parent->$_) } qw(backoff rate_limits));
    }
  }
);

# $dsn: a Sentry::DSN
sub for_dsn ($class, $dsn) {
  Sentry::Process->detect_fork;
  return $States{ $dsn->to_string } //= $class->new;
}

# Until when (monotonic) the process drops traces on its own: Sentry
# rate-limits transactions or spans (or everything), or could not be
# reached. Unlike sentry-python, a limit of another category (e.g. logs)
# does not count: it would sample traces down that Sentry still takes.
sub throttled_until ($self) {
  my $limits = $self->rate_limits;
  return max $limits->limited_until('transaction'),
    $limits->limited_until('span'), $self->backoff->suspended_until;
}

# True the first time only, for each warning
sub is_first_warning ($self, $warning) {
  return !$self->_warned->{$warning}++;
}

# False for the state of a parent process in a forked child
sub is_current ($self) {
  return Sentry::Process->owns($self->owner);
}

# For tests: forgets everything this process learned
sub reset_all ($class) {
  %States = ();
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Transport::State - Internal: what the process knows about a Sentry server

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Rate
limits, backoff and client reports per DSN, shared by all transports
sending there, so that clients created per request do not forget them. A
forked child keeps the rate limits and backoff of its parent, but counts
its own discards.

=cut
