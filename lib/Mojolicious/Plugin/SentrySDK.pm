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

  # around_dispatch also covers hooks, bridges and rendering, not only the
  # action
  $app->hook(
    around_dispatch => sub ($next, $c) {
      Sentry::Hub->get_current_hub->with_scope(sub ($scope) {
        $c->stash->{'sentry.scope'} = $scope;

        # Code running outside of any request, e.g. callbacks of non-blocking
        # calls, writes to the process-wide root scope. Its breadcrumbs
        # belong to other requests.
        $scope->clear_breadcrumbs();

        my $request = _request_data($c->req);
        $scope->add_event_processor(
          sub ($event, $hint) {
            $event->{request} //= $request;
            $event->{modules}{Mojolicious} = $Mojolicious::VERSION;
            return $event;
          }
        );

        try {
          $next->();
        } catch {
          my $exception = $_;

          # A failing SDK must not replace the application's exception
          try {
            Sentry::SDK->capture_exception($exception);
          } catch {
            logger->error("Capturing exception failed: $_");
          };

          die $exception;
        };
      });
    }
  );

  $app->hook(
    around_action => sub ($next, $c, $action, $last) {
      return $next->() unless $last;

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

      return $next->();
    }
  );

  # Emitted once the response has been rendered. For delayed responses and
  # exceptions that happens after around_dispatch has popped the scope.
  $app->hook(
    after_dispatch => sub ($c) {
      my $transaction = delete $c->stash->{'sentry.transaction'} or return;

      Sentry::Hub->get_current_hub->run_in_scope(
        $c->stash->{'sentry.scope'},
        sub ($scope) {
          my $status = $c->res->code;
          $transaction->set_http_status($status) if $status;
          $transaction->finish();
        }
      );
    }
  );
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
