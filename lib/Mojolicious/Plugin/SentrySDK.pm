package Mojolicious::Plugin::SentrySDK;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Mojolicious;
use Mojo::Parameters;
use Sentry::DataScrubber            ();
use Sentry::Logger                  qw(logger);
use Sentry::Scope                   ();
use Sentry::SDK                     ();
use Sentry::Transport::Sender::Mojo ();
use Sentry::Try                     qw(try_catch);

sub register ($self, $app, $conf) {
  $app->hook(
    before_server_start => sub ($server, $app) {
      Sentry::SDK->init({ project_root => $app->home->to_string, $conf->%* });
    }
  );

  # around_dispatch also covers hooks, bridges and rendering, not only the
  # action
  $app->hook(
    around_dispatch => sub ($next, $c) {

      # Events are sent in the background of the loop serving the request,
      # never making it wait
      _guarded(sub { Sentry::Transport::Sender::Mojo->loop_iterates });
      Sentry::Scope->with_isolation_scope(sub ($isolation) {
        _guarded(sub { _start_request($c, $isolation) });
        $next->();
      });
    }
  );

  $app->hook(
    around_action => sub ($next, $c, $action, $last) {
      _guarded(sub { _start_transaction($c) }) if $last;
      return $next->();
    }
  );

  # Normally the response has been rendered here. For delayed responses
  # this runs later, after around_dispatch has left the request scope.
  $app->hook(
    after_dispatch => sub ($c) {
      my $transaction = $c->stash->{'sentry.transaction'} or return;
      _guarded(sub {
        _finish_transaction(
          $transaction,
          $c->stash->{'sentry.scopes'},
          $c->stash->{'sentry.request_data'},
          $c->res->code
        );
      });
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
          _guarded(sub {
            Sentry::Scope->get_current_scope->capture_exception(
              $exception,
              {
                mechanism => { type => 'auto.http.mojolicious', handled => 0 }
              }
            );
          }) if defined $exception;
          $reply_exception->($c, $exception, @args);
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

# Each request is a trace of its own. Breadcrumbs and spans recorded
# outside of requests (e.g. by timers) belong to no request.
sub _start_request ($c, $isolation) {
  my $current = Sentry::Scope->get_current_scope;
  $c->stash->{'sentry.scopes'} = [$isolation, $current];
  $_->set_span(undef)->set_transaction_name(undef) for $isolation, $current;

  my $request_data
    = _lazy_request_data($c->req, $c->app->sessions->cookie_name);
  $c->stash->{'sentry.request_data'} = $request_data;
  $isolation->set_new_propagation_context->clear_breadcrumbs
    ->add_event_processor(_request_processor($request_data));
  $isolation->last_event_id(undef);
  return;
}

sub _start_transaction ($c) {
  my $transaction_name = $c->match->endpoint->to_string || '/';
  my $current          = Sentry::Scope->get_current_scope;
  my $transaction      = $current->start_transaction({
    name => $transaction_name, op => 'http.server', });
  $c->stash->{'sentry.transaction'} = $transaction;
  $current->set_transaction_name($transaction_name)->set_span($transaction);

  # Requests that are never rendered (client went away, missing render after
  # render_later) don't reach after_dispatch. The closure must not hold the
  # controller: the controller holds the transaction via its stash and the
  # closure via its tx, so every request would leak.
  my ($scopes, $request_data)
    = $c->stash->@{qw(sentry.scopes sentry.request_data)};
  $c->tx->on(
    finish => sub ($tx) {
      _guarded(sub {
        _finish_transaction($transaction, $scopes, $request_data,
          $tx->res->code);
      });
    }
  );
}

sub _finish_transaction ($transaction, $scopes, $request_data, $status) {
  return if defined $transaction->timestamp;

  _in_scopes(
    $scopes,
    sub {
      # Only sampled transactions are sent, only they need the request data
      $transaction->request($request_data->())
        if $transaction->sampled && $request_data;
      $transaction->set_http_status($status) if $status;
      $transaction->finish();
    }
  );
}

sub _in_request_scope ($c, $cb) {
  return _in_scopes($c->stash->{'sentry.scopes'}, $cb);
}

sub _in_scopes ($scopes, $cb) {
  return $scopes ? Sentry::Scope->use_scopes($scopes->@*, $cb) : $cb->();
}

# A failing SDK must not change what the application does
sub _guarded ($cb) {
  try_catch($cb, sub ($error) { logger->error("Sentry::SDK failed: $error") });
  return;
}

# A named factory on purpose: an anonymous sub created inside the dispatch
# hook would keep the hook's lexicals, including the controller, alive via
# the scope in the stash
sub _request_processor ($request_data) {
  return sub ($event, $hint) {
    $event->{request} //= { $request_data->()->%* };
    $event->{modules}{Mojolicious} = $Mojolicious::VERSION;
    return $event;
  };
}

# Collecting the request data parses and scrubs the body. Most requests send
# neither an error nor a sampled transaction, so do it on demand, once.
# Holding the request is fine: unlike the controller, it holds nothing that
# holds the scope.
sub _lazy_request_data ($req, $session_cookie) {
  my $data;
  return sub { $data //= _request_data($req, $session_cookie) };
}

# The session cookie holds the session, whatever the application calls it
sub _request_data ($req, $session_cookie) {
  my $scrubber = Sentry::DataScrubber->from_current_client($session_cookie);
  my %cookies  = map { ($_->name, $_->value) } $req->cookies->@*;
  my $url      = $req->url->to_abs->query(Mojo::Parameters->new);

  return {
    url          => $scrubber->url($url),
    method       => $req->method,
    query_string => $scrubber->params($req->url->query->to_hash),
    data         => $scrubber->body($req->body_params->to_hash),
    cookies      => $scrubber->cookies(\%cookies),
    headers      => $scrubber->headers($req->headers->to_hash),
    env          => $scrubber->env(\%ENV),
  };
}

1;

=encoding utf8

=head1 NAME

Mojolicious::Plugin::SentrySDK - Sentry plugin for Mojolicious

=head1 SYNOPSIS

  $app->plugin(SentrySDK => { dsn => '...', traces_sample_rate => 0.1 });

=head1 DESCRIPTION

Captures exceptions and records a transaction per routed request. It
initializes the SDK with the given options when the server starts;
L<Sentry::SDK/"project_root"> defaults to the application's home.

Every request runs in its own isolation and current scope (see
L<Sentry::SDK/"SCOPES">), cloned from those of the process in
L<Mojolicious/"around_dispatch"> and kept until the response has been
rendered. Breadcrumbs, tags, users and contexts set during the request stay
in its scopes; breadcrumbs and spans recorded outside of requests are not
attached to its events.

Callbacks of promises, L<Mojo::IOLoop> timers and non-blocking user agent
requests run in the scopes of the request that registered them (see
L<Sentry::Integration::MojoIOLoop>), also after it has left
C<around_dispatch>. For other callbacks, e.g. of events of the transaction
or a WebSocket, enter the request's scopes again:

  $c->on(message => sub ($c, $message) {
    $c->sentry->run_in_scope(sub ($scope) {
      Sentry::SDK->capture_message("got $message");
    });
  });

The request data (URL, headers, form parameters) is collected and scrubbed
only when an event or a sampled transaction needs it.

=head2 Plugin order

Load this plugin before other plugins: hooks registered earlier run outside
of the request scope, and a C<reply.exception> helper defined later replaces
the one this plugin uses to capture exceptions.

=head2 Tests

The SDK is initialized in L<Mojolicious/"before_server_start">, which
L<Test::Mojo> triggers as well. Pass no C<dsn> in the test configuration, or
your tests send events and transactions to Sentry. To check what the
application reports, pass a L<Sentry::Transport::Memory> as option
C<transport> instead (see L<Sentry::Transport::Memory/"TESTING AN
APPLICATION">).

L<Mojo::Server::CGI> emits this hook only since Mojolicious 9.16. With older
versions call L<Sentry::SDK/"init"> yourself when running as CGI.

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

=head1 SEE ALSO

L<Sentry::SDK>.

=cut
