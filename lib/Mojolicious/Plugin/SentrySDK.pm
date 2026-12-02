package Mojolicious::Plugin::SentrySDK;
use Mojo::Base 'Mojolicious::Plugin', -signatures;

use Mojolicious;
use Mojo::Parameters;
use Sentry::DataScrubber;
use Sentry::Logger 'logger';
use Sentry::SDK;
use Try::Tiny;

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
      $base_scope //= $hub->get_current_scope->clone->clear_breadcrumbs;

      my $scope = $base_scope->clone;
      $c->stash->{'sentry.scope'} = $scope;
      _guarded(sub {
        $scope->add_event_processor(_request_processor(
          _request_data($c->req)));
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
        _finish_transaction($transaction, $c->stash->{'sentry.scope'},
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
          _guarded(sub { Sentry::SDK->capture_exception($exception) })
            if defined $exception;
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
    name    => $transaction_name,
    op      => 'http.server',
    request => _request_data($c->req),
  });
  $c->stash->{'sentry.transaction'} = $transaction;

  Sentry::SDK->configure_scope(sub ($scope) {
    $scope->set_transaction_name($transaction_name);
    $scope->set_span($transaction);
  });

  # Requests that are never rendered (client went away, missing render after
  # render_later) don't reach after_dispatch. The closure must not hold the
  # controller: the controller holds the transaction, which holds the
  # closure, and the cycle would leak every request.
  my $scope = $c->stash->{'sentry.scope'};
  $c->tx->on(
    finish => sub ($tx) {
      _guarded(sub {
        _finish_transaction($transaction, $scope, $tx->res->code);
      });
    }
  );
}

sub _finish_transaction ($transaction, $scope, $status) {
  return if defined $transaction->timestamp;

  Sentry::Hub->get_current_hub->run_in_scope(
    $scope,
    sub ($scope) {
      $transaction->set_http_status($status) if $status;
      $transaction->finish();
    }
  );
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
sub _request_processor ($request) {
  return sub ($event, $hint) {
    $event->{request} //= $request;
    $event->{modules}{Mojolicious} = $Mojolicious::VERSION;
    return $event;
  };
}

sub _request_data ($req) {
  my $scrubber = Sentry::DataScrubber->from_current_client;
  my %cookies  = map { ($_->name, $_->value) } $req->cookies->@*;
  my $url      = $req->url->to_abs->clone->query(Mojo::Parameters->new);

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
callback, make it current explicitly:

  my $scope = $c->stash('sentry.scope');
  Mojo::IOLoop->timer(1 => sub {
    Sentry::Hub->get_current_hub->run_in_scope($scope, sub ($scope) {
      $scope->set_user({ id => $user_id });
      Sentry::SDK->capture_message('done');
    });
  });

=head1 OPTIONS

=head2 register

  my $config = $plugin->register(Mojolicious->new);
  my $config = $plugin->register(Mojolicious->new, \%options);

Register Sentry in L<Mojolicious> application.

=head1 SEE ALSO

L<Sentry::SDK>.

=cut
