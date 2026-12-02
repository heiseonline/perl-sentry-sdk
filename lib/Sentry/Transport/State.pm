package Sentry::Transport::State;
use Sentry::Base -base;

use Sentry::Transport::Backoff       ();
use Sentry::Transport::ClientReports ();
use Sentry::Transport::RateLimits    ();
use Time::HiRes;

# What the process knows about a Sentry server, shared by all transports
# sending there: clients created per request (CGI) must not forget rate
# limits or discards. A forked child starts afresh: the limits apply to it
# as well, but its parent reports its own discards.

has backoff        => sub { Sentry::Transport::Backoff->new };
has client_reports => sub { Sentry::Transport::ClientReports->new };
has rate_limits    => sub { Sentry::Transport::RateLimits->new };

# When client reports were sent last
has reported_at => sub {Time::HiRes::time};

has pid => sub {$$};

my %States;    # sentry URL => state of the process

sub for_url ($class, $url) {
  my $state = $States{$url};
  return $state if $state && $state->is_current;
  return $States{$url} = $class->new;
}

# False for the state of a parent process in a forked child
sub is_current ($self) {
  return $self->pid == $$ ? 1 : 0;
}

# For tests: forgets everything this process learned
sub reset_all ($class) {
  %States = ();
  return;
}

1;
