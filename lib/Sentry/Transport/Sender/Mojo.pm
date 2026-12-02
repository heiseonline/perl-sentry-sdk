package Sentry::Transport::Sender::Mojo;
use Mojo::Base -base, -signatures;

use Mojo::IOLoop;
use Mojo::UserAgent;
use Sentry::Transport::Response;
use Time::HiRes;

# Posts requests (Sentry::Transport::Request) with Mojo::UserAgent: in the
# background inside a running Mojo::IOLoop, otherwise right away

use constant _MAX_PENDING     => 30;
use constant _DEFAULT_TIMEOUT => 2;

has _http => sub {
  Mojo::UserAgent->new(request_timeout => 5, connect_timeout => 1);
};

# Process-wide: requests of all senders count. Belongs to the process $Pid:
# a forked child starts afresh.
my $Pid        = $$;
my $Generation = 0;    # to recognize requests sent before a reset
my $Pending    = 0;    # requests sent in the background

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
  return;
}

sub _detect_fork () {
  _start_afresh() unless $Pid == $$;
  return;
}

# For tests: forgets everything this process learned about its loop
sub reset_process_state ($package) {
  _start_afresh();
  undef $Loop_pid;
  undef $Probe_pid;
  return;
}

sub _send_in_background () {
  return 0 unless Mojo::IOLoop->is_running;
  return 1 if ($Loop_pid // 0) == $$;

  # Until then, requests are sent synchronously
  if (($Probe_pid // 0) != $$) {
    $Probe_pid = $$;
    Mojo::IOLoop->next_tick(sub { $Loop_pid = $$ });
  }
  return 0;
}

# Returns the requests that were rejected
sub send ($self, @requests) {
  _detect_fork();
  my @rejected;

  for my $request (@requests) {
    if (!_send_in_background()) {
      $request->on_response->(_response($self->_http->post(
        $request->url => $request->headers,
        $request->body
      )));
      next;
    }

    # In an event loop (e.g. Mojolicious), don't make the request wait
    if ($Pending >= _MAX_PENDING) {
      push @rejected, $request;
      next;
    }

    $Pending++;
    my $generation = $Generation;
    $self->_http->post(
      $request->url => $request->headers,
      $request->body,
      sub ($ua, $tx) {

        # A request of the parent process, forgotten by _detect_fork
        _detect_fork();
        return unless $generation == $Generation;

        $Pending--;
        $request->on_response->(_response($tx));
      }
    );
  }

  return @rejected;
}

sub _response ($tx) {
  my $res = $tx->res;
  return Sentry::Transport::Response->new(
    status      => $res->code,
    error       => ($res->error // {})->{message},
    rate_limits => $res->headers->header('X-Sentry-Rate-Limits'),
    retry_after => $res->headers->header('Retry-After'),
  );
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

# Workers that are stopped gracefully exit normally; give pending requests a
# chance. Exits that skip END blocks (POSIX::_exit, kill -9) lose them.
END { __PACKAGE__->flush }

1;
