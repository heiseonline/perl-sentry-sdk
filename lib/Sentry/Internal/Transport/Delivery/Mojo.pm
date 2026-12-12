package Sentry::Internal::Transport::Delivery::Mojo;
use Sentry::Internal::Base 'Sentry::Internal::Transport::Delivery';

use Sentry::Internal::Type                qw(instance_of);
use List::Util                            qw(none);
use Sentry::Internal::AtExit              qw(is_exiting);
use Sentry::Internal::Deadline            ();
use Sentry::Internal::Logger              qw(logger);
use Sentry::Internal::Process             ();
use Sentry::Internal::Transport::Response ();
use Sentry::Internal::Transport::Retry    ();
use Sentry::Internal::Try                 qw(try_catch);

# Posts requests (Sentry::Internal::Transport::Request) in the background of a running
# Mojo::IOLoop, so that a worker serving many requests on one loop does not
# wait for Sentry. Only for applications that run Mojo::IOLoop anyway: never
# loads Mojolicious unless the loop runs, and uses only API that
# Mojolicious 8.0 already had. Everything else is sent by the blocking
# delivery.

use constant _MAX_PENDING => 30;

# Generous: they only bound the pending requests. A handler blocking the
# loop must not make a healthy Sentry look unreachable.
use constant _CONNECT_TIMEOUT => 10;
use constant _REQUEST_TIMEOUT => 30;

# Requests run at once, each on a connection of its own, so that one Sentry
# leaves unanswered holds up none of the others. One of them is kept for the
# next request, and only while it gets used: a prefork server would
# otherwise hold several idle connections per worker. The idle timeout
# applies to running requests as well, so it is not shorter than them; not
# MOJO_INACTIVITY_TIMEOUT, which is meant for the application's server.
use constant _KEPT_CONNECTIONS => 1;
use constant _IDLE_TIMEOUT     => _REQUEST_TIMEOUT;

# A request still pending after this has been dropped without callback.
# Through a proxy, the CONNECT gets both timeouts and the request another.
use constant _GIVE_UP_AFTER => _CONNECT_TIMEOUT + 2 * _REQUEST_TIMEOUT + 5;

use constant _LOOP_API => (
  ['Mojo::IOLoop',  qw(singleton is_running next_tick reactor timer remove)],
  ['Mojo::IOLoop',  qw(on has_subscribers subscribers)],
  ['Mojo::Reactor', qw(timer)],
);
use constant _CLIENT_API => (
  ['Mojo::IOLoop::TLS', qw(can_tls)],
  [
    'Mojo::UserAgent',
    qw(new post connect_timeout request_timeout inactivity_timeout),
    qw(max_connections insecure),
    qw(ca max_redirects proxy on)
  ],
  ['Mojo::UserAgent::Proxy',  qw(http https)],
  ['Mojo::Transaction::HTTP', qw(req res on)],
  ['Mojo::Message::Request',  qw(headers)],
  ['Mojo::Message::Response', qw(code error headers content)],
  ['Mojo::Headers',           qw(header remove)],
  ['Mojo::Content::Single',   qw(auto_decompress auto_upgrade unsubscribe)],
);

has connection =>
  (isa => instance_of('Sentry::Internal::Transport::Connection'));

# The application does not wait for requests in the background
has waited => (default => !!0);

# The proxy and the certificates of the connection, nothing of the
# environment: neither MOJO_INSECURE nor MOJO_CA_FILE nor MOJO_MAX_REDIRECTS
has user_agent => (
  is      => 'lazy',
  default => sub ($self) {
    my $connection = $self->connection;
    my $proxy      = $connection->proxy;
    my $ua         = Mojo::UserAgent->new(
      connect_timeout    => _CONNECT_TIMEOUT,
      request_timeout    => _REQUEST_TIMEOUT,
      inactivity_timeout => _IDLE_TIMEOUT,
      max_connections    => _KEPT_CONNECTIONS,
      insecure           => 0,
      ca                 => $connection->ca_certs,

      # A redirect would take the credentials and the event elsewhere
      max_redirects => 0,
    );
    $ua->proxy->http($proxy)->https($proxy);
    $ua->on(start => \&_without_response_body);

    # Since Mojolicious 9.x, so that IO::Socket::SSL defaults an application
    # changed cannot turn verification off
    $ua->tls_options({ $connection->ssl_options->%* })
      if $ua->can('tls_options');
    return $ua;
  }
);

# Only status and headers count. Kept, decompressed or parsed into parts,
# the body would let the endpoint fill the memory or disk (a gzip bomb
# inflates a thousandfold) and block the loop.
# A 1xx response is followed by a new one.
sub _without_response_body ($ua, $tx) {
  $tx->req->headers->remove('Accept-Encoding');
  _drop_body($tx);
  $tx->on(unexpected => \&_drop_body);
  return;
}

sub _drop_body ($tx, @) {
  my $content = $tx->res->content;
  $content->auto_decompress(0)->auto_upgrade(0)->unsubscribe('read');
  return;
}

# The requests sent in the background (id => { request, called_back_by: the
# Sentry::Internal::Deadline by which the loop has called back, and while a
# retry waits: retry_at, the Sentry::Internal::Deadline it is due by, and
# failed, the response that made it retry }), of all Mojo deliveries of the
# process. A callback whose requests are no longer these is one of a parent
# process or of a loop since reset: a forked child starts afresh, leaving
# the parent's requests to the parent.
my $Requests = Sentry::Internal::Process->per_process(sub { {} });

# A child forked inside a running loop inherits its "running" state, but must
# not rely on it: it usually exits without returning to the loop, and an EV
# loop does not even work in a child without EV::loop_fork. Only a loop seen
# iterating in this process delivers background requests.
my $Loop = Sentry::Internal::Process->per_process(
  sub { { iterates => !!0, probing => !!0, stopping => !!0 } });

# Not per process, unlike the above: a forked child runs the same
# Mojolicious, so what the parent found missing or broken is so in the
# child, and the ids only need to be unique among $Requests. Process-wide
# like the loop: one disabled delivery disables those of all clients, which
# then send with the blocking delivery, losing nothing.
my $Last_id = 0;
my ($Loop_api_checked, $Client_api_checked);
my $Unusable;    # why the blocking delivery sends everything
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__,
  sub {
    $Last_id = 0;
    undef $_ for $Unusable, $Loop_api_checked, $Client_api_checked;
  }
);

# Mojo::IOLoop->reset drops the requests without calling back. Mojolicious
# 8.0 does not tell (no reset event); there they are counted until their
# timeouts must have expired.
sub _pending () {
  my $requests = $Requests->get;
  _give_up($requests,
    grep { $requests->{$_}{called_back_by}->has_passed } keys $requests->%*);
  return scalar keys $requests->%*;
}

# Ends requests the loop will not call back for: each request taken gets
# its response (see Sentry::Internal::Transport::Delivery). That the loop dropped
# them says nothing about Sentry.
sub _give_up ($requests, @ids) {
  for my $id (@ids) {
    (delete $requests->{$id})->{request}
      ->respond(Sentry::Internal::Transport::Response->new(
        error        => 'dropped by Mojo::IOLoop',
        inconclusive => !!1
      ));
  }
  return;
}

sub _watch_reset () {
  my $loop = Mojo::IOLoop->singleton;
  $loop->on(reset => \&_on_reset)
    if !$loop->has_subscribers('reset')
    || none { $_ == \&_on_reset } $loop->subscribers('reset')->@*;
  return;
}

# Callbacks of requests sent before are ignored from now on
sub _on_reset ($loop) {
  my $requests = $Requests->get;
  $Requests->clear;
  _give_up($requests, keys $requests->%*);
  return;
}

# Whether requests sent now go out in the background. A failure to tell
# disables it.
sub is_usable ($self) {
  return try_catch(
    \&_is_usable,
    sub ($error) {
      __PACKAGE__->disable("Checking the loop failed: $error");
      return !!0;
    }
  );
}

sub _is_usable () {
  return !!0 if defined $Unusable;

  # Loaded by the application, e.g. by Mojolicious; never by the SDK
  return !!0 if !$INC{'Mojo/IOLoop.pm'};
  return !!0 if !_check_api(\$Loop_api_checked, _LOOP_API);
  return !!0 if !_takes_requests();

  # Part of Mojolicious, so installed with the running loop; an application
  # that did not load it would otherwise wait for every event
  return !!0 if !$INC{'Mojo/UserAgent.pm'} && !_load_user_agent();
  return !!0 if !_check_api(\$Client_api_checked, _CLIENT_API);
  my $loop = $Loop->get;
  return !!1 if $loop->{iterates};

  # Until then, the blocking delivery sends. A tick run in a forked child
  # tells the child's loop, not this one.
  if (!$loop->{probing}) {
    $loop->{probing} = !!1;
    Mojo::IOLoop->next_tick(sub { $Loop->get->{iterates} = !!1 });
  }
  return !!0;
}

sub _load_user_agent () {
  return try_catch(
    sub { require Mojo::UserAgent; !!1 },
    sub ($error) {
      __PACKAGE__->disable("Loading Mojo::UserAgent failed: $error");
      return !!0;
    }
  );
}

# Whether the loop runs and will go on. At exit it never does, also if the
# process left it from inside a callback (e.g. a prefork worker whose
# manager is gone, or the application calling exit): its reactor then may
# still say it runs.
sub _loop_runs () {
  return !is_exiting() && Mojo::IOLoop->is_running;
}

# Also a loop stopping gracefully takes requests: callbacks may still run
# once it stopped (e.g. the end of a transaction whose client went away),
# and its process waits for them at exit (see flush), not in the callback
sub _takes_requests () {
  return _loop_runs() || (!is_exiting() && $Loop->get->{stopping});
}

# Whether it rejects further requests: process-wide, like the loop
sub is_full ($self) {
  return _pending() >= _MAX_PENDING;
}

# For the Mojolicious plugin: a request the loop received proves that the
# loop iterates in this process, so the first events of a prefork worker
# need not wait for it
sub loop_iterates ($package) {
  $Loop->get->{iterates} = !!1
    if !defined $Unusable && Mojo::IOLoop->is_running;
  return;
}

# For the Mojolicious plugin: the loop of this process stops gracefully
# (e.g. that of a prefork worker), after which the process exits
sub loop_stops_gracefully ($package) {
  $Loop->get->{stopping} = !!1;
  return;
}

sub _check_api ($checked, @api) {
  return !!1 if $$checked++;

  return try_catch(
    sub {
      for my $api (@api) {
        my ($class, @methods) = $api->@*;
        my @missing = grep { !$class->can($_) } @methods;
        die "$class lacks @missing\n" if @missing;
      }
      return !!1;
    },
    sub ($error) {
      __PACKAGE__->disable($error);
      return !!0;
    }
  );
}

# After a failure the blocking delivery takes over for good
sub disable ($package, $reason) {
  chomp $reason;
  logger->warn("Not sending in the background of Mojo::IOLoop: $reason",
    __PACKAGE__)
    if !defined $Unusable;
  $Unusable = $reason;
  return;
}

# False if full, or if it cannot send at all: it is disabled then
# Whether no request is pending in the background of this process
sub is_idle ($package) {
  return _pending() == 0;
}

# Runs $cb; the requests it sends close their connection once answered,
# e.g. those of an idle flusher, after which nothing may come for long.
# Package variable for local.
our $Without_keep_alive = !!0;    ## no critic (Variables::ProhibitPackageVars)

sub without_keep_alive ($package, $cb) {
  local $Without_keep_alive = !!1;    ## no critic (Variables::ProhibitLocalVars)
  return $cb->();
}

sub send ($self, $request) {
  return !!0 if $self->is_full;

  my $pending = $Requests->get;
  my $id      = ++$Last_id;
  return try_catch(
    sub {
      die "Mojo::IOLoop::TLS cannot do TLS: IO::Socket::SSL 2.009+ required\n"
        if $self->connection->is_https && !Mojo::IOLoop::TLS->can_tls;
      _watch_reset();
      $pending->{$id} = {
        request        => $request,
        called_back_by => Sentry::Internal::Deadline->after(_GIVE_UP_AFTER),
      };
      $self->_post($request, _headers($request), $pending, $id);
      return !!1;
    },
    sub ($error) {
      __PACKAGE__->disable($error);
      delete $pending->{$id};
      return !!0;
    }
  );
}

# Taken when the request is sent: its retries keep them, also after
# without_keep_alive returned
sub _headers ($request) {
  my %headers = $request->headers->%*;
  $headers{Connection} = 'close' if $Without_keep_alive;
  return \%headers;
}

# A request failing without response may be posted again after a pause
# (Sentry::Internal::Transport::Retry), on a timer: the loop goes on meanwhile. It
# stays pending until it is done.
sub _post ($self, $request, $headers, $pending, $id) {
  $self->user_agent->post(
    $request->url => {%$headers},
    $request->body,
    sub ($ua, $tx) {

      # A request of the parent process, of a loop since reset, or given
      # up on
      return unless _is_pending($pending, $id);

      my $response = _response($tx);
      return
        if $self->_retry_later($request, $headers, $pending, $id, $response);

      delete $pending->{$id};
      $request->respond($response);
    }
  );
  return;
}

# Whether the request is to be posted again. In a callback of the loop,
# which a failure must not reach: the request then ends.
sub _retry_later ($self, $request, $headers, $pending, $id, $response) {
  return try_catch(
    sub {
      $self->_schedule_retry($request, $headers, $pending, $id, $response);
    },
    sub ($error) {
      logger->error("Retrying failed: $error", __PACKAGE__);
      return !!0;
    }
  );
}

sub _schedule_retry ($self, $request, $headers, $pending, $id, $response) {
  my $pause = $request->retry_pause($response, $self->waited) // return !!0;
  logger->log(
    sprintf(
      'Sending %s failed: %s, retrying in %.1fs',
      $request->description, $response->description, $pause
    ),
    __PACKAGE__
  );
  $pending->{$id} = {
    request        => $request,
    called_back_by =>
      Sentry::Internal::Deadline->after($pause + _GIVE_UP_AFTER),
    retry_at => Sentry::Internal::Deadline->after($pause),
    failed   => $response,
  };
  $self->retry_timer($pause,
    sub { $self->_retry($request, $headers, $pending, $id, $response) });
  return !!1;
}

# On a timer, where dying would reach the loop: a failure ends the request
# with the response that made it retry
sub _retry ($self, $request, $headers, $pending, $id, $failed) {
  return unless _is_pending($pending, $id);
  delete $pending->{$id}->@{qw(retry_at failed)};
  my $posted
    = try_catch(sub { $request->may_retry }, sub ($) { !!0 }) && try_catch(
      sub { $self->_post($request, $headers, $pending, $id); !!1 },
      sub ($error) {
        __PACKAGE__->disable("Sending again failed: $error");
        return !!0;
      }
    );
  return if $posted;

  delete $pending->{$id};
  $request->respond($failed);
  return;
}

sub _is_pending ($pending, $id) {
  return $pending == $Requests->get && exists $pending->{$id};
}

# On the reactor: Sentry::Integration::MojoIOLoop holds back the timers of
# Mojo::IOLoop at exit, when the SDK runs the loop to finish sending, and
# would bind them to the application's scopes
sub retry_timer ($self, $seconds, $cb) {
  Mojo::IOLoop->singleton->reactor->timer($seconds => $cb);
  return;
}

# A response it cannot read counts as failure of the SDK: its API drifted
sub _response ($tx) {
  return try_catch(
    sub { _read_response($tx) },
    sub ($error) {
      __PACKAGE__->disable("Reading the response failed: $error");
      return Sentry::Internal::Transport::Response->new(
        error     => 'unreadable response',
        sdk_error => !!1
      );
    }
  );
}

# The errors of Mojo::UserAgent that may be gone a moment later: connecting
# (see Sentry::Internal::Transport::Retry) and its timeout, the connection closed
# without response, the timeouts. Not failed name resolution, TLS failures
# nor limits.
use constant _TRANSIENT_ERROR => qr{
  \A(?:
    Connect\ timeout|
    Premature\ connection\ close|
    Inactivity\ timeout|
    Request\ timeout
  )\z
}x;

# A handler blocking the loop lets these expire as well: they say nothing
# about Sentry
use constant _TIMEOUT => qr/\A(?:Connect|Inactivity|Request) timeout\z/;

sub _is_transient ($error) {
  return !!0 if !defined $error;
  my ($socket_error) = $error =~ /\ACan't connect: (.*)\z/s;
  return Sentry::Internal::Transport::Retry->is_socket_error($socket_error
      // $error)
    || !!($error =~ _TRANSIENT_ERROR);
}

# At exit: the requests end by $deadline (shutdown_timeout). One whose retry
# leaves no time for the attempt is lost now, so the exit need not wait for
# it.
sub _end_by ($deadline) {
  my $requests = $Requests->get;
  for my $id (keys $requests->%*) {
    next if !exists $requests->{$id};    # ended by another's response
    my ($request, $retry_at, $failed)
      = $requests->{$id}->@{qw(request retry_at failed)};
    $request->shorten_to($deadline);
    next
      if !$retry_at
      || $retry_at->remaining + Sentry::Internal::Transport::Retry::MIN_ATTEMPT
      <= $deadline->remaining;
    delete $requests->{$id};

    # Cut short: the deadline ended it, which says nothing about Sentry
    $request->shorten_to(Sentry::Internal::Deadline->after(0));
    $request->respond($failed);
  }
  return;
}

sub _read_response ($tx) {
  my $res   = $tx->res;
  my $error = ($res->error // {})->{message};
  return Sentry::Internal::Transport::Response->new(
    status       => $res->code,
    error        => $error,
    transient    => _is_transient($error),
    inconclusive => !!(defined $error && $error =~ _TIMEOUT),
    rate_limits  => $res->headers->header(
      Sentry::Internal::Transport::Response::RATE_LIMITS_HEADER),
    retry_after => $res->headers->header(
      Sentry::Internal::Transport::Response::RETRY_AFTER_HEADER),
  );
}

sub flush ($self, $deadline) {
  _end_by($deadline) if is_exiting();
  return 1           if _pending() == 0;

  while (_pending() > 0 && !_loop_runs()) {
    last if $deadline->has_passed;
    my $remaining = $deadline->remaining;

    # one_tick may otherwise wait for an event long past the deadline. The
    # reactor's: the loop's refuses while the reactor says it runs.
    my $timer = Mojo::IOLoop->timer($remaining => sub { });
    Mojo::IOLoop->singleton->reactor->one_tick;
    Mojo::IOLoop->remove($timer);
  }

  return _pending() == 0;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Transport::Delivery::Mojo - Internal: posts envelopes in the background of Mojo::IOLoop

=head1 DESCRIPTION

Internal L<Sentry::Internal::Transport::Delivery> of L<Sentry::Transport::Http>. Inside a running
L<Mojo::IOLoop>, envelopes are posted with L<Mojo::UserAgent> without
waiting for the response, at most 30 at a time, through the proxy and with
the certificates of its L<Sentry::Internal::Transport::Connection>. Redirects are not
followed. A request failing without response for a transient reason is
posted again once its L<Sentry::Internal::Transport::Retry> paused, on a timer of
the loop, and counts as pending until then. Its timeouts are
L<inconclusive|Sentry::Internal::Transport::Response/"inconclusive">: a handler
blocking the loop lets them expire as well. If the API it relies on is
missing or fails, it warns once and the blocking delivery sends
everything.

Certificates are verified: C<insecure> is off whatever C<MOJO_INSECURE>
says. Mojolicious versions with C<tls_options> get the verification mode
explicitly; with older ones it is IO::Socket::SSL's default for clients,
which an application can change with C<IO::Socket::SSL::set_defaults>.

C<user_agent> is the L<Mojo::UserAgent> it posts with, made of the
connection unless given. C<retry_timer($seconds, $cb)> pauses before a retry, on
a timer of the reactor, which L<Sentry::Integration::MojoIOLoop> does not
hold back at exit.

=cut
