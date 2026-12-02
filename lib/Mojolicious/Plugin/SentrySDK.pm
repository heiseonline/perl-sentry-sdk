package Mojolicious::Plugin::SentrySDK;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Mojolicious;
use Mojo::Parameters;
use Sentry::DataScrubber;
use Sentry::Logger qw(logger);
use Sentry::SDK;
use Try::Tiny qw(catch try);

sub register ($self, $app, $conf) {
  $app->hook(
    before_server_start => sub ($server, $app) {
      Sentry::SDK->init($conf);
    }
  );

  # Callbacks of non-blocking calls run in the process-wide root scope and
  # may change it at any time. Requests therefore start from the root scope
  # as it was when the first request came in, without its breadcrumbs.
  my $base_scope;

  # around_dispatch also covers hooks, bridges and rendering, not only the
  # action
  $app->hook(
    around_dispatch => sub ($next, $c) {
      my $hub = Sentry::Hub->get_current_hub;
      $base_scope //= _snapshot($hub->get_current_scope);

      my $scope = $base_scope->clone->set_new_propagation_context;
      $c->stash->{'sentry.scope'} = $scope;
      _guarded(sub {
        my $request_data
          = _lazy_request_data($c->req, $c->app->sessions->cookie_name);
        $c->stash->{'sentry.request_data'} = $request_data;
        $scope->add_event_processor(_request_processor($request_data));
      });

      $hub->run_in_scope($scope, sub ($scope) { $next->() });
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
        _finish_transaction($transaction,
          $c->stash->@{qw(sentry.scope sentry.request_data)},
          $c->res->code);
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
            Sentry::Hub->get_current_hub->capture_exception(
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
      _in_request_scope($c, sub { $cb->(Sentry::Hub->get_current_scope) });
    }
  );
}

sub _start_transaction ($c) {
  my $transaction_name = $c->match->endpoint->to_string || '/';
  my $transaction      = Sentry::SDK->start_transaction({
    name => $transaction_name, op => 'http.server', });
  $c->stash->{'sentry.transaction'} = $transaction;

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_transaction_name($transaction_name);
    $scope->set_span($transaction);
  });

  # Requests that are never rendered (client went away, missing render after
  # render_later) don't reach after_dispatch. The closure must not hold the
  # controller: the controller holds the transaction via its stash and the
  # closure via its tx, so every request would leak.
  my ($scope, $request_data)
    = $c->stash->@{qw(sentry.scope sentry.request_data)};
  $c->tx->on(
    finish => sub ($tx) {
      _guarded(sub {
        _finish_transaction($transaction, $scope, $request_data,
          $tx->res->code);
      });
    }
  );
}

sub _finish_transaction ($transaction, $scope, $request_data, $status) {
  return if defined $transaction->timestamp;

  Sentry::Hub->get_current_hub->run_in_scope(
    $scope,
    sub ($scope) {
      # Only sampled transactions are sent, only they need the request data
      $transaction->request($request_data->())
        if $transaction->sampled && $request_data;
      $transaction->set_http_status($status) if $status;
      $transaction->finish();
    }
  );
}

# The root scope as it is at the first request, without what belongs to
# whatever ran outside of requests until then
sub _snapshot ($root_scope) {
  my $snapshot = $root_scope->clone->clear_breadcrumbs;
  $snapshot->set_span(undef);
  $snapshot->set_transaction_name(undef);
  return $snapshot;
}

sub _in_request_scope ($c, $cb) {
  my $scope = $c->stash->{'sentry.scope'} or return $cb->();
  return Sentry::Hub->get_current_hub->run_in_scope($scope, $cb);
}

# A failing SDK must not change what the application does
sub _guarded ($cb) {
  try {
    $cb->();
  } catch {
    logger->error("Sentry::SDK failed: $_");
  };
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

Captures exceptions and records a transaction per routed request.

Every request runs in its own scope, from L<Mojolicious/"around_dispatch">
until the response has been rendered. Breadcrumbs, tags, users and contexts
set during the request stay in that scope.

Callbacks of non-blocking operations (timers, non-blocking user agent
requests, promises) run after the request scope has been left, in the
process-wide root scope. Anything they set via
L<Sentry::SDK/"configure_scope"> stays there and applies to everything
captured later by this process. To work on the request scope in such a
callback, make it current again:

  Mojo::IOLoop->timer(1 => sub {
    $c->sentry->run_in_scope(sub ($scope) {
      $scope->set_user({ id => $user_id });
      Sentry::SDK->capture_message('done');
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
your tests send events and transactions to Sentry.

L<Mojo::Server::CGI> emits this hook only since Mojolicious 9.16. With older
versions call L<Sentry::SDK/"init"> yourself when running as CGI.

=head1 HELPERS

=head2 sentry->run_in_scope

  $c->sentry->run_in_scope(sub ($scope) { ... });

Runs the callback with the scope of the request as current scope.

=head1 OPTIONS

=head2 register

  my $config = $plugin->register(Mojolicious->new);
  my $config = $plugin->register(Mojolicious->new, \%options);

Register Sentry in L<Mojolicious> application.

=head1 SEE ALSO

L<Sentry::SDK>.

=cut
