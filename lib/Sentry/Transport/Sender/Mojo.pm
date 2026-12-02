package Sentry::Transport::Sender::Mojo;
use Sentry::Base -base;

use Sentry::Logger              qw(logger);
use Sentry::Transport::Response ();
use Time::HiRes;

# Posts requests (Sentry::Transport::Request) in the background of a running
# Mojo::IOLoop, so that a worker serving many requests on one loop does not
# wait for Sentry. Only for applications that run Mojolicious anyway: never
# loads it, and uses only API that Mojolicious 8.0 already had. Everything
# else is sent by the blocking sender.

use constant _MAX_PENDING     => 30;
use constant _DEFAULT_TIMEOUT => 2;

# Generous: they only bound the pending requests. A handler blocking the
# loop must not make a healthy Sentry look unreachable.
use constant _CONNECT_TIMEOUT => 10;
use constant _REQUEST_TIMEOUT => 30;

use constant _REQUIRED_API => (
  ['Mojo::IOLoop',    qw(is_running next_tick one_tick timer remove)],
  ['Mojo::UserAgent', qw(new post connect_timeout request_timeout insecure)],
  ['Mojo::Transaction::HTTP', qw(res)],
  ['Mojo::Message::Response', qw(code error headers)],
  ['Mojo::Headers',           qw(header)],
);

# Certificates are verified, whatever MOJO_INSECURE says
has _http => sub {
  Mojo::UserAgent->new(
    connect_timeout => _CONNECT_TIMEOUT,
    request_timeout => _REQUEST_TIMEOUT,
    insecure        => 0,
  );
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

my $Api_checked;
my $Unusable;          # why the blocking sender sends everything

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

# For tests: forgets everything this process learned
sub reset_process_state ($package) {
  _start_afresh();
  undef $Loop_pid;
  undef $Probe_pid;
  undef $Unusable;
  undef $Api_checked;
  return;
}

# Whether requests sent now go out in the background
sub is_usable ($package) {
  return 0 if defined $Unusable;

  # Loaded by the application, e.g. by Mojolicious; never by the SDK
  return 0 if !$INC{'Mojo/IOLoop.pm'} || !$INC{'Mojo/UserAgent.pm'};
  return 0 if !$package->_check_api;
  return 0 if !Mojo::IOLoop->is_running;
  return 1 if ($Loop_pid // 0) == $$;

  # Until then, the blocking sender sends
  if (($Probe_pid // 0) != $$) {
    $Probe_pid = $$;
    Mojo::IOLoop->next_tick(sub { $Loop_pid = $$ });
  }
  return 0;
}

sub _check_api ($package) {
  return 1 if $Api_checked++;

  my $fits = eval {
    for my $api (_REQUIRED_API) {
      my ($class, @methods) = $api->@*;
      my @missing = grep { !$class->can($_) } @methods;
      die "$class lacks @missing\n" if @missing;
    }
    1;
  };
  $package->disable($@) if !$fits;
  return $fits ? 1 : 0;
}

# After a failure the blocking sender takes over for good
sub disable ($package, $reason) {
  chomp $reason;
  logger->warn("Not sending in the background of Mojo::IOLoop: $reason",
    __PACKAGE__)
    if !defined $Unusable;
  $Unusable = $reason;
  return;
}

# Returns the requests that were rejected
sub send ($self, @requests) {
  _detect_fork();
  my @rejected;

  for my $request (@requests) {
    if ($Pending >= _MAX_PENDING) {
      push @rejected, $request;
      next;
    }

    my $generation = $Generation;
    $Pending++;
    my $posted = eval {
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
      1;
    };
    next if $posted;

    my $error = $@;
    $Pending--;
    die $error;
  }

  return @rejected;
}

# A response it cannot read counts as failed request
sub _response ($tx) {
  my $response = eval { _read_response($tx) };
  return $response if $response;

  __PACKAGE__->disable("Reading the response failed: $@");
  return Sentry::Transport::Response->new(error => 'unreadable response');
}

sub _read_response ($tx) {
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
  return 1 if $Pending == 0;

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

=encoding utf8

=head1 NAME

Sentry::Transport::Sender::Mojo - Internal: posts envelopes in the background of Mojo::IOLoop

=head1 DESCRIPTION

Internal sender of L<Sentry::Transport::Http>. Inside a running
L<Mojo::IOLoop> of an application that loaded Mojolicious, envelopes are
posted with L<Mojo::UserAgent> without waiting for the response, at most
30 at a time. If the API it relies on is missing or fails, it warns once
and the blocking sender sends everything.

=cut
