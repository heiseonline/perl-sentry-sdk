package Mojolicious::Plugin::SentrySDK;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Mojolicious;
use Hash::Util::FieldHash                       qw(fieldhash);
use List::Util                                  qw(any);
use Mojo::IOLoop                                ();
use Scalar::Util                                qw(weaken);
use Sentry::Integration::DieHandler             ();
use Sentry::Integration::MojoIOLoop             ();
use Sentry::Internal::CallContext               ();
use Sentry::Internal::Client::Scheduler         ();
use Sentry::Internal::Client::Cores             ();
use Sentry::Internal::Runtime                   qw(MOJO PSGI);
use Sentry::Scope                               ();
use Sentry::SDK                                 ();
use Sentry::Internal::Transport::Delivery::Mojo ();
use Sentry::Instrumentation                     qw(guarded guarded_callback);
use Sentry::Instrumentation::Web::Request qw(http_method http_transaction_name);
use Sentry::Instrumentation::Web::RequestData::Mojo ();
use Sentry::Internal::Exception                     ();
use Sentry::Internal::Guard                         ();
use Sentry::Internal::Stacktrace                    ();
use Sentry::Internal::ReportedExceptions            ();
use Sentry::Internal::Unhandled                     ();
use Sentry::Internal::TransactionSource             ();
use Sub::Util                                       qw(set_subname subname);

# What init loads, before preforking servers fork their workers: an
# application initializing the SDK in each worker would load it once per
# worker
require Sentry::Client;

# Its hooks around the request run in a chain of closures Mojolicious
# makes for each hook: a layer, see Sentry::Integration::HiddenFrames
Sentry::Internal::Stacktrace->register_frame_filter(
  __PACKAGE__,
  kind  => Sentry::Internal::Stacktrace::SDK_CODE,
  layer => [qw(around_dispatch around_action)]
);

# Of its root spans and the exceptions it captures
sub origin ($self) {'auto.http.mojolicious'}

sub register ($self, $app, $conf) {
  # The release health of the application is that of its requests:
  # commands serving none (hypnotoad hot deploys and stops, routes, eval,
  # job workers) would each add a session
  # Spec: telemetry/sessions/#session-modes
  Sentry::Internal::Runtime->runs_web_application;

  # Right away, not when a server starts: commands, job queue workers and
  # code run at startup report as well. Preforking servers fork after this,
  # which the transport handles. Without options, a client the application
  # initialized itself stays.
  Sentry::SDK->init({ project_root => $app->home->to_string, $conf->%* })
    if $conf->%* || !Sentry::Scope->get_client->is_active;

  # Its event loop serves the requests of a daemon, or of each worker of a
  # preforking one, which inherits the timer of the manager
  $app->hook(
    before_server_start => sub ($server, @) {
      _send_due_while_waiting($server->ioloop)
        if $server->isa('Mojo::Server::Daemon');
    }
  );

  # The manager of a preforking server (prefork, hypnotoad) forks its
  # workers after this; each would keep a copy of the connection the
  # manager opened for events at startup. It serves no requests: what it
  # logs is sent while it waits for heartbeats, not only at exit.
  $app->hook(
    before_server_start => sub ($server, @) {
      return if !$server->isa('Mojo::Server::Prefork');
      guarded(sub { Sentry::Internal::Client::Cores->current->disconnect });
      for my $subscriber (\&_send_due, \&_ignore_signals_after_server) {
        $server->on(wait => $subscriber)
          if !any { $_ == $subscriber } $server->subscribers('wait')->@*;
      }

      # Run in each worker: the manager runs no loop
      Mojo::IOLoop->next_tick(\&_ignore_signals_after_server);
      _ignore_signals_after_server();
      my $loop = $server->ioloop;
      $loop->on(finish => \&_on_graceful_stop)
        if !any { $_ == \&_on_graceful_stop } $loop->subscribers('finish')->@*;
    }
  );

  # around_dispatch also covers hooks, bridges and rendering, not only the
  # action. Mojolicious turns string exceptions into Mojo::Exception objects
  # with a die handler of its own, which hides the SDK's: where they were
  # thrown, the variables of the frames and the string itself would be lost.
  $app->hook(
    around_dispatch => set_subname(
      __PACKAGE__ . '::around_dispatch' => sub ($next, $c) {

        # Events are sent in the background of the loop serving the request,
        # never making it wait
        guarded(
          sub { Sentry::Internal::Transport::Delivery::Mojo->loop_iterates });
        Sentry::Instrumentation::Web::Request->in_scopes(sub ($isolation) {
          guarded(sub { _start_request($c, $isolation) });
          Sentry::Integration::DieHandler->in_front($next);
        });
      }
    )
  );

  $app->hook(
    around_action => set_subname(
      __PACKAGE__ . '::around_action' => sub ($next, $c, $action, $last) {
        guarded(sub { _describe_endpoint($c, $action) }) if $last;
        guarded(sub { _name_callbacks($c->app->routes, $action) });
        return $next->();
      }
    )
  );

  $app->hook(
    after_dispatch => sub ($c) {
      my $request = $c->stash->{'sentry.request'} or return;
      guarded(sub { _after_dispatch($c, $request) });
    }
  );

  # Mojolicious renders all exceptions with this helper: exceptions of
  # actions and hooks, rejected promises, and explicit calls by the app.
  # It may run after the request scope has been left, so enter it again.
  my $reply_exception = $app->renderer->helpers->{'reply.exception'};
  $app->helper(
    'reply.exception' => sub ($c, $exception = undef, @args) {
      _in_request_scope(
        $c,
        sub {
          # Not again in this request, e.g. captured by the application, or
          # the page failed the same way before. Long-lived exception
          # objects (e.g. in a constant) may be reported by every request.
          guarded(sub {
            Sentry::Internal::Unhandled->capture($exception,
              __PACKAGE__->origin);
          }) if defined $exception;

          # Rendering the page may fail, too: the exception leaves the
          # application, the reactor reports it (see
          # Sentry::Integration::MojoIOLoop). Mojolicious calls this outside
          # of around_dispatch, with its own die handler hiding ours. Taken
          # before: a string thrown again replaces the frames of its throw.
          my $shown
            = defined $exception && guarded(sub { _failure_of($exception) });
          return Sentry::Internal::Guard->call(
            sub {
              Sentry::Integration::DieHandler->in_front(
                sub { $reply_exception->($c, $exception, @args) });
            },
            sub ($failed, $error) {
              _on_failed_exception_page($error, $shown) if defined $error;
            }
          );
        }
      );
    }
  );

  $app->helper(
    'sentry.run_in_scope' => sub ($c, $cb) {
      _in_request_scope($c,
        sub { $cb->(Sentry::Scope->get_isolation_scope) });
    }
  );
}

# Like the periodic flusher of
# https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation: a
# server waiting for requests sends its ended sessions, logs and spans once
# they are due, not only with its next request. Once per loop: servers
# restart on the same loop, e.g. those of Test::Mojo.
use constant _SEND_DUE_INTERVAL => 5;
fieldhash my %Sends_due;

# Requests leave logs and metrics to their batches while the loop does
Sentry::Internal::Client::Scheduler->register_loop(
  __PACKAGE__,
  sub {
    return
         %Sends_due
      && $Sends_due{ Mojo::IOLoop->singleton }
      && Sentry::Internal::Transport::Delivery::Mojo->is_usable;
  }
);

sub _send_due_while_waiting ($loop) {
  return if $Sends_due{$loop}++;

  # A reset drops the timer; the next server start arms it again
  $loop->once(reset => sub ($loop, @) { delete $Sends_due{$loop} })
    if $loop->can('once');
  _check_due_after($loop);
  return;
}

# Seconds to the next check while requests to Sentry are pending
use constant _BUSY_RECHECK_INTERVAL => 1;

# Armed again after each check, as the client and with it its
# batch_flush_interval may change
sub _check_due_after ($loop, $seconds = undef) {
  $loop->timer(
    $seconds
      // Sentry::Internal::CallContext->current->core->due_check_interval(
        _SEND_DUE_INTERVAL),
    sub ($loop, @) {
      my $busy = !_send_due_when_idle();
      _check_due_after($loop, $busy ? _BUSY_RECHECK_INTERVAL : undef);
    }
  );
  return;
}

# Only in the background of the loop: until the loop delivery takes
# requests (e.g. in a worker that served none yet), the blocking one would
# send and keep its connection for good. Not while a request to Sentry is
# pending: what is due would go out on a second connection, and soon after
# anyway. What it sends keeps no connection: the next send may be a minute
# away. Returns false while requests are pending.
sub _send_due_when_idle () {
  my $delivery = 'Sentry::Internal::Transport::Delivery::Mojo';
  return !!1 if !$delivery->is_usable;
  return !!0 if !$delivery->is_idle;
  guarded(sub {
    $delivery->without_keep_alive(
      sub { Sentry::Internal::Client::Cores->current->send_due });
  });
  return !!1;
}

# Prefork sets its handlers with local as it runs: in place now for the
# prefork command, only once the manager waits and in the workers for
# hypnotoad, which starts the server before (and handles USR2 itself)
sub _ignore_signals_after_server (@) {
  Sentry::Internal::Runtime->ignores_after_server(qw(QUIT TTIN TTOU USR2));
  return;
}

# A worker stopping gracefully (on QUIT, at its accepts limit) has no use
# for Prefork's handler anymore, which only stops the loop again: run by a
# QUIT while the worker leaves the server, it fails, its server being gone.
# What its last requests send goes out in the background as well, to be
# waited for at exit.
sub _on_graceful_stop ($loop, @) {
  $SIG{QUIT} = 'IGNORE';    ## no critic (Variables::RequireLocalizedPunctuationVars)
  guarded(
    sub { Sentry::Internal::Transport::Delivery::Mojo->loop_stops_gracefully });
  return;
}

# Workers fork between two waits: disconnected again, the manager leaves
# them no connection
sub _send_due ($server) {
  guarded(sub {
    my $core = Sentry::Internal::Client::Cores->current;
    $core->disconnect if $core->send_due;
  });
  return;
}

# Each request is a trace of its own. Breadcrumbs and spans recorded
# outside of requests (e.g. by timers) belong to no request.
sub _start_request ($c, $isolation) {
  # Not a failure of this request, see _on_failed_exception_page
  Sentry::Integration::MojoIOLoop->forget_failure;

  # Sent in the background, nothing to hold back
  my $req    = $c->req;
  my $server = _server($req);
  Sentry::Internal::Runtime->serves_requests($server) if $server;
  my $request = Sentry::Instrumentation::Web::Request->begin(
    data => Sentry::Instrumentation::Web::RequestData::Mojo->new(
      req            => $req,
      local_port     => $c->tx->local_port,
      remote_address => $c->tx->remote_address,
      session_cookie => $c->app->sessions->cookie_name,
    ),
    name =>
      http_transaction_name($req->method, $req->url->path->to_abs_string),
    source => Sentry::Internal::TransactionSource::URL,
    origin => __PACKAGE__->origin,
    hold   => 0,
  );
  $c->stash->{'sentry.request'} = $request;

  # Taken once the request's span runs: it forked the current scope
  $c->stash->{'sentry.scopes'} = [$isolation, Sentry::Scope->get_current_scope];
  $request->span->set_attribute(
    'sentry.module.Mojolicious' => "$Mojolicious::VERSION");

  # The span ends once the response has been written, or the
  # connection closed, also for requests that are never rendered. The
  # closure must not hold the controller: the controller holds the request
  # via its stash and the closure via its tx, so every request would leak.
  # A PSGI server, not Mojo::IOLoop, finishes it when it closes the body
  # and may check $! and $? afterwards
  my $lost = _watch_client($c->tx);
  $c->tx->on(
    finish => sub ($tx, @) {
      my $finish = sub {
        return                              if $request->finished;
        _note_closed_connection($isolation) if $lost->();
        $request->finish($tx->res->code);
      };
      Mojo::IOLoop->is_running ? guarded($finish) : guarded_callback($finish);
    }
  );
  return;
}

# Whether the connection closed before the response had been produced
# completely, with the servers built on Mojo::IOLoop (daemon, prefork,
# hypnotoad); CGI and PSGI have no connection to watch. Proxies such as nginx
# close as soon as they have the whole response, often before the daemon's
# last write cycle (every response before Mojolicious 9.52, streamed ones
# since), so a closed connection alone does not tell. The daemon finishes the
# Mojo::Transaction on close, which is why the check runs before its handlers.
sub _watch_client ($tx) {
  my $id     = $tx->connection                      // return sub {0};
  my $stream = Mojo::IOLoop->singleton->stream($id) // return sub {0};

  my $lost;
  weaken(my $weak = $tx);
  my $check  = sub (@) { $lost //= !($weak && $weak->is_finished) };
  my @events = qw(close error);
  unshift $stream->subscribers($_)->@*, $check for @events;
  $tx->on(finish => sub (@) { $stream->unsubscribe($_ => $check) for @events });
  return sub {$lost};
}

sub _after_dispatch ($c, $request) {
  Sentry::Integration::MojoIOLoop->forget_failure;

  # Static files would outnumber the requests of the application
  return $request->drop_span if $c->stash->{'mojo.static'};

  _name_without_action($c, $request) if !$c->stash->{'sentry.routed'};

  # The request ends with the handshake; the WebSocket may stay open for
  # hours
  $request->finish($c->res->code) if $c->tx->is_websocket;
  return;
}

# The server if it serves many requests: daemons run the loop, PSGI servers
# tell; Mojo::Server::CGI does neither
sub _server ($req) {
  my $env = $req->env;
  return $env->{'psgi.run_once'} ? undef : PSGI
    if exists $env->{'psgi.version'};
  return Mojo::IOLoop->is_running ? MOJO : undef;
}

sub _note_closed_connection ($isolation) {
  $isolation->add_breadcrumb({
    category => 'http',
    level    => 'info',
    message  => 'The connection closed before the response was complete',
  });
  return;
}

# A request no action answered: after its route if a bridge stopped it
# (e.g. a login check). Named after their path, those no route matches
# (scanners, mistyped links) would make a transaction each: a server span
# without route is named after its method, as Sentry's conventions name it.
sub _name_without_action ($c, $request) {
  my $endpoint = $c->match->endpoint;
  return $endpoint
    ? _set_route($c, $request, $endpoint)
    : $request->set_name(http_method($c->req->method), 'route');
}

sub _set_route ($c, $request, $endpoint) {
  $c->stash->{'sentry.routed'} = !!1;
  return $request->set_route($endpoint->to_string || '/');
}

# The route and the action (controller method or named callback) that
# answers
sub _describe_endpoint ($c, $action) {
  my $request = $c->stash->{'sentry.request'} or return;
  _set_route($c, $request, $c->match->endpoint);
  my $function = Sentry::Internal::Stacktrace->declared_name($action);
  $request->set_function_name($function) if defined $function;
  return;
}

# Anonymous callbacks (all of a Mojolicious::Lite application) are named
# after their route ("main::GET /users/:id"), one of several routes after
# the first. Routes are walked once per anonymous action: one that no route
# names (e.g. a method installed as anonymous sub) stays anonymous.
fieldhash my %Walked_for;

sub _name_callbacks ($routes, $action) {
  return
       if ref $action ne 'CODE'
    || subname($action) !~ /::__ANON__\z/
    || $Walked_for{$action}++;
  _name_route_callbacks($routes);
  return;
}

sub _name_route_callbacks ($route) {
  for my $child ($route->children->@*) {
    Sentry::Internal::Stacktrace->name_anonymous_sub($child->to->{cb},
      _route_name($child));
    _name_route_callbacks($child);
  }
  return;
}

# Mojolicious 9 renamed via to methods
sub _route_name ($route) {
  my $methods = $route->can('methods') ? $route->methods : $route->via;
  return ($methods && $methods->@* ? join('|', $methods->@*) : 'ANY') . ' '
    . ($route->to_string || '/');
}

# Failing again the same way, e.g. in a layout both pages use, is no
# failure of its own. Others are reported by the reactor, in the request.
sub _on_failed_exception_page ($error, $shown) {
  Sentry::Internal::ReportedExceptions->mark($error,
    Sentry::Scope->get_isolation_scope)
    if $shown && ($shown eq (_failure_of($error) // ''));
  Sentry::Integration::MojoIOLoop->note_failure($error);
  return;
}

# Type, message and place of the throw; undef if the place is unknown: the
# same message from elsewhere is another failure
sub _failure_of ($thrown) {
  my $exception = Sentry::Internal::Exception->new(thrown => $thrown);
  my $frame     = ($exception->caller_frames // [])->[0] or return undef;
  return join "\0", $exception->type, $exception->message, $frame->@[1, 2];
}

sub _in_request_scope ($c, $cb) {
  my $scopes = $c->stash->{'sentry.scopes'};
  return $scopes ? Sentry::Scope->use_scopes($scopes->@*, $cb) : $cb->();
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Mojolicious::Plugin::SentrySDK - Sentry plugin for Mojolicious

=head1 SYNOPSIS

  $app->plugin(SentrySDK => { dsn => '...', traces_sample_rate => 0.1 });

=head1 DESCRIPTION

Captures exceptions and records a root span per request (op
C<http.server>, origin C<auto.http.mojolicious>), named after method and
route (e.g. C<GET /users/:id>, source C<route>, the route as
C<http.route>, the controller method or named callback that ran as
C<code.function.name>), with the attribute C<sentry.module.Mojolicious> (the
version of Mojolicious). Static files get no span. The span ends with the
HTTP status once the response has been written (attribute
C<http.response.status_code>, status C<error> from 400 on), that of a
WebSocket with the handshake; ending it sends it with the spans of the
request. If the connection closes before the response has been produced
completely (with the daemon, prefork or hypnotoad servers), e.g. because
the client went away, it ends with status C<ok>, whatever the HTTP status,
with a breadcrumb in the request's scope. A proxy closing the connection
right after the last byte is no client going away.

A request a bridge (C<under>) stops is named after its route as well. A
request no route matches (e.g. a scanner's, answered with 404) is named
after its method alone (e.g. C<GET>, source C<route>), the low-cardinality
name the
L<span spec|https://develop.sentry.dev/sdk/telemetry/spans/> asks for:
after its path, every path asked for would be a transaction of its own.
L<Sentry::SDK/"traces_sampler"> and L<Sentry::SDK/"ignore_spans"> see
method and path (e.g. C<GET /not-found>, ids and tokens replaced by
C<*>, source C<url>), as the route is not known yet when the request
begins.

It initializes the SDK with the given options when it is registered, so
commands and job queue workers of the application report as well, with
L<Sentry::SDK/"project_root"> defaulting to the application's home. Without
options it initializes the SDK only if no client is active, and keeps one
the application initialized itself, with that client's C<project_root> (by
default the working directory at C<init>).

Every request runs in its own isolation and current scope (see
L<Sentry::SDK/"SCOPES">), cloned from those of the process in
L<Mojolicious/"around_dispatch"> and kept until the response has been
rendered. Breadcrumbs, tags, users and contexts set during the request stay
in its scopes; breadcrumbs and spans recorded outside of requests are not
attached to its events.

Callbacks of promises, L<Mojo::IOLoop> timers and non-blocking user agent
requests run in the scopes of the request that registered them (see
L<Sentry::Integration::MojoIOLoop>), also after it has left
C<around_dispatch>. For other callbacks, e.g. of events of the
L<Mojo::Transaction> or a WebSocket, enter the request's scopes again:

  $c->on(message => sub ($c, $message) {
    $c->sentry->run_in_scope(sub ($scope) {
      Sentry::SDK->capture_message("got $message");
    });
  });

String exceptions of actions, hooks and bridges are reported
as strings (type C<Error>, with the frames and variables of the place they
were thrown), as without Mojolicious, although Mojolicious wraps them in
L<Mojo::Exception> objects; the same failure groups into the same issue
under any server. A L<Mojo::Exception> the application throws itself keeps
its type.

An exception the application captured itself in the request's isolation
scope before rendering it with C<reply.exception> is not reported again;
one captured in a nested C<with_isolation_scope>, C<new_trace> or
C<continue_trace> (see L<Sentry::SDK>) is. If rendering
the exception page fails as well, the exception leaves the application.
Under Mojolicious's own servers (daemon, prefork, hypnotoad, L<Test::Mojo>)
L<Sentry::Integration::MojoIOLoop> reports it in the request's scopes,
unless it is the same failure again (same type, message and place of the
throw, e.g. of a layout both pages use); under PSGI or CGI the server gets
it.

The request data (URL, headers, form parameters) is collected and scrubbed
only when an event or a recorded root span needs it; root spans carry
method, URL, query and the headers that describe the request.

In Sentry's stack frames, anonymous route callbacks (those of
L<Mojolicious::Lite> applications) are named after their route, e.g.
C<main::GET /users/:id> (C<ANY> for routes of any method), once the first of
them runs: Sentry groups stack frames by function, and those of all
anonymous subroutines of a package look alike. A callback of several routes
is named after the first one, other anonymous actions (e.g. methods
installed as anonymous subroutines) keep theirs. The callbacks themselves
keep their names (C<caller>, L<Carp>). A frame of another anonymous
subroutine declared on a line of a route callback's statements (e.g.
C<< ->then(sub {...}) >>) is named after that route, too.

=head2 Plugin order

Load this plugin before other plugins: hooks registered earlier run outside
of the request scope, and a C<reply.exception> helper defined later replaces
the one this plugin uses to capture exceptions.

=head2 Deployment

With the preforking servers (L<Mojo::Server::Prefork> and
L<Mojo::Server::Hypnotoad>, e.g. C<./app.pl prefork> or C<hypnotoad
app.pl>), the plugin initializes the SDK in the manager, and the workers
fork from it. Before they do, the manager closes the connection it may
have opened for events captured at startup. As it serves no requests, the
manager sends its logs and metrics (e.g. of L<Mojo::Log> with
C<< enable_logs => ['MojoLog'] >>, see L<Sentry::SDK/enable_logs>) while
it waits for the heartbeats of its workers, once they are due, and closes
the connection again. Each worker sends its events on connections of its
own, in the background of its event loop, and
its sessions, logs and spans once they are due also while it waits for
requests (as does the server of C<daemon>); outside
of requests, its events get a trace of its own. The manager never sends
events of a worker.

A worker stopped gracefully finishes its requests and then sends what is
still pending, waiting at most L<Sentry::SDK/"shutdown_timeout"> before
it exits. The manager stops workers gracefully on C<QUIT> (C<hypnotoad
-s>), on hot deployment (C<hypnotoad> again or C<USR2>), when a worker
misses its heartbeats or has accepted its maximum of connections
(C<accepts>), and with C<TTOU>. Callbacks of timers and requests of the
application no longer run then. Another C<QUIT> while it exits (from
systemd, which signals every process of the service, or from the manager,
which sends it to a worker already exiting at its C<accepts>) does not cut
that short: from the start of its graceful stop, the worker ignores
C<QUIT>, as do programs it starts from then on. On C<INT> and C<TERM> the manager kills its workers right
away: what they had not sent yet is lost.

systemd stops a service with C<TERM> (to all of its processes, or with
C<KillMode=process> to the manager only), which kills the workers right
away, too; it also does so after an C<ExecStop> command has returned. For
a graceful stop of C<prefork> or C<hypnotoad>, set C<KillSignal=SIGQUIT>
and a C<TimeoutStopSec> above the server's C<graceful_timeout>.

Behind a reverse proxy, the URL of the request (scheme) and the client
address in events are what Mojolicious makes of the request: with
C<--proxy>, C<MOJO_REVERSE_PROXY> or L<Mojo::Server/"reverse_proxy"> it
takes them from C<X-Forwarded-Proto> and C<X-Forwarded-For>, with
C<trusted_proxies> (newer Mojolicious) only up to the first address no
trusted proxy added; without, it ignores both headers. The client address
and C<X-Forwarded-For> are only sent with
L<Sentry::SDK/"send_default_pii">. Mojolicious does not read
C<X-Forwarded-Host>: the host is the one of the C<Host> header the proxy
passes on.

=head2 Tests

The SDK is initialized when the plugin is registered, i.e. when
L<Test::Mojo> creates the application as well. Pass C<< dsn => '' >> in
the test configuration, or your tests send events and spans to
Sentry: without a C<dsn> option, C<SENTRY_DSN> is read. To check what the
application reports, start L<Sentry::Test> in the test: it captures instead
of sending, whatever the configuration says.

=head1 HELPERS

=head2 sentry->run_in_scope

  $c->sentry->run_in_scope(sub ($scope) { ... });

Runs the callback with the isolation and current scope of the request in
effect and passes the isolation scope. Returns the callback's result.

=head1 OPTIONS

=head2 register

  my $config = $plugin->register(Mojolicious->new);
  my $config = $plugin->register(Mojolicious->new, \%options);

Register Sentry in L<Mojolicious> application.

=head2 origin

C<auto.http.mojolicious>: the origin of its root spans and the mechanism
of the exceptions it captures.

=head1 SEE ALSO

L<Sentry::SDK>.

=cut
