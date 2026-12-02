package Sentry::Transport::Http;
use Mojo::Base -base, -signatures;

use HTTP::Status qw(HTTP_INTERNAL_SERVER_ERROR HTTP_TOO_MANY_REQUESTS);
use Mojo::IOLoop;
use Mojo::UserAgent;
use Sentry::Envelope;
use Sentry::Logger qw(logger);
use Sentry::SDK    ();
use Sentry::Transport::Backoff;
use Sentry::Transport::RateLimits;
use Time::HiRes;

use constant _SENTRY_API_VERSION => '7';
use constant _MAX_PENDING        => 30;
use constant _DEFAULT_TIMEOUT    => 2;

has dsn => undef;

has _http => sub {
  Mojo::UserAgent->new(request_timeout => 5, connect_timeout => 1);
};
has _sentry_client => sub { 'sentry.perl/' . Sentry::SDK->VERSION };
has _headers       => sub ($self) {
  my @auth = (
    'Sentry sentry_version=' . _SENTRY_API_VERSION,
    'sentry_client=' . $self->_sentry_client,
    'sentry_key=' . $self->dsn->user,
  );

  my $pass = $self->dsn->pass;
  push @auth, "sentry_secret=$pass" if $pass;

  return {
    'Content-Type'  => 'application/x-sentry-envelope',
    'User-Agent'    => $self->_sentry_client,
    'X-Sentry-Auth' => join(', ', @auth),
  };
};
has _sentry_url => sub ($self) {
  my $dsn = $self->dsn;
  die 'DSN missing' unless $dsn;

  return sprintf('%s://%s%s/api/%d',
    $dsn->protocol, $dsn->host_port, $dsn->path, $dsn->project_id);
};

# Process-wide, so that clients created per request (CGI) share the state.
# Belongs to the process $Pid: a forked child starts afresh.
my $Pid        = $$;
my $Generation = 0;    # of the state, to recognize requests sent before a reset
my %Rate_limits;       # sentry URL => Sentry::Transport::RateLimits
my %Backoffs;          # sentry URL => Sentry::Transport::Backoff
my $Pending = 0;       # requests sent in the background

# A child forked inside a running loop inherits its "running" state, but must
# not rely on it: it usually exits without returning to the loop, and an EV
# loop does not even work in a child without EV::loop_fork. Only a loop seen
# iterating in this process ($Loop_pid) delivers background requests.
my $Loop_pid;
my $Probe_pid;         # the process that waits for its loop to iterate

sub _start_afresh () {
  $Pid     = $$;
  $Pending = 0;
  $Generation++;
  %Rate_limits = %Backoffs = ();
  return;
}

sub _detect_fork () {
  _start_afresh() unless $Pid == $$;
  return;
}

# For tests: forgets everything this process learned about Sentry and its loop
sub reset_process_state ($package) {
  _start_afresh();
  undef $Loop_pid;
  undef $Probe_pid;
  return;
}

sub _rate_limits ($self) {
  _detect_fork();
  return $Rate_limits{ $self->_sentry_url }
    //= Sentry::Transport::RateLimits->new;
}

sub _backoff ($self) {
  _detect_fork();
  return $Backoffs{ $self->_sentry_url } //= Sentry::Transport::Backoff->new;
}

sub _send_in_background () {
  return 0 unless Mojo::IOLoop->is_running;
  return 1 if ($Loop_pid // 0) == $$;

  # Until then, events are sent synchronously
  if (($Probe_pid // 0) != $$) {
    $Probe_pid = $$;
    Mojo::IOLoop->next_tick(sub { $Loop_pid = $$ });
  }
  return 0;
}

# $sampling_context: the dynamic sampling context known of the event's trace
sub send ($self, $event, $sampling_context = undef) {
  return unless $self->dsn;

  my $event_id = $event->{event_id} // '';

  # A Sentry that is down or rate limits us must not slow down the
  # application with requests that are going to fail anyway
  if ($self->_backoff->is_suspended) {
    logger->log("Sentry unavailable, dropping event $event_id", __PACKAGE__);
    return;
  }

  my $envelope
    = Sentry::Envelope->for_event($event, $self->dsn, $sampling_context);
  my $rate_limits = $self->_rate_limits;
  for my $item ($envelope->remove_items(sub ($item) {
    $rate_limits->is_limited($item->category);
  })) {
    logger->log(
      sprintf(
        'Rate limited, dropping %s of event %s', $item->type, $event_id
      ),
      __PACKAGE__
    );
  }
  return unless $envelope->items->@*;

  my $url  = $self->_sentry_url . '/envelope/';
  my $body = $envelope->serialize;
  logger->log(sprintf('Sending event %s (%d bytes)', $event_id, length $body),
    __PACKAGE__);

  # In an event loop (e.g. Mojolicious), don't make the request wait
  if (_send_in_background()) {
    if ($Pending >= _MAX_PENDING) {
      logger->warn(_MAX_PENDING . " requests pending, dropping event $event_id",
        __PACKAGE__);
      return;
    }

    $Pending++;
    my $generation = $Generation;
    $self->_http->post(
      $url => $self->_headers,
      $body,
      sub ($ua, $tx) {

        # A request of the parent process, forgotten by _detect_fork
        _detect_fork();
        return unless $generation == $Generation;

        $Pending--;
        $self->_handle_response($tx, $event_id);
      }
    );
    return;
  }

  $self->_handle_response($self->_http->post($url => $self->_headers, $body),
    $event_id);
  return;
}

sub _handle_response ($self, $tx, $event_id) {
  my $res  = $tx->res;
  my $code = $res->code;

  logger->log(
    sprintf(
      'Sentry request for event %s done: %s',
      $event_id, $code // 'no response'
    ),
    __PACKAGE__
  );

  $self->_rate_limits->update($code, $res->headers);

  if (!defined $code || $code >= HTTP_INTERNAL_SERVER_ERROR) {
    my $error = ($res->error // {})->{message} // $code // 'no response';
    my $delay = $self->_backoff->failure;
    logger->warn(
      defined $delay
      ? "Error: $error, suspending for ${delay}s"
      : "Error: $error",
      __PACKAGE__
    );
    return;
  }

  $self->_backoff->success;

  if ($code == HTTP_TOO_MANY_REQUESTS) {
    logger->warn("Rate limited (event $event_id)", __PACKAGE__);
    return;
  }

  if ($res->is_error) {
    logger->error("Sentry rejected event $event_id: $code", __PACKAGE__);
  }

  # The response body is of no use; parsing it would only expose the
  # process to whatever a server or proxy in between sends
  return;
}

sub flush ($package, $timeout = undef) {
  _detect_fork();
  $timeout //= _DEFAULT_TIMEOUT;

  my $deadline = Time::HiRes::time + $timeout;
  while ($Pending > 0 && !Mojo::IOLoop->is_running) {
    my $remaining = $deadline - Time::HiRes::time;
    last if $remaining <= 0;

    # one_tick may otherwise wait for an event long past the deadline
    my $timer = Mojo::IOLoop->timer($remaining => sub { });
    Mojo::IOLoop->one_tick;
    Mojo::IOLoop->remove($timer);
  }

  return $Pending == 0;
}

# Workers that are stopped gracefully exit normally; give pending events a
# chance. Exits that skip END blocks (POSIX::_exit, kill -9) lose them.
END { __PACKAGE__->flush }

1;
