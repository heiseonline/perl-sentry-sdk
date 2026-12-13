package Sentry::Internal::Scope::ToEvent;
use Sentry::Internal::Base;

use Sentry::Internal::Scope::Trace ();

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/#applying-scope-data-to-events

# The data of the scope; the step "scope" of the client's
# Sentry::Internal::Client::EventPipeline. In place: the pipeline passes a
# copy. $client: the one the trace of the scope's events depends on.
sub apply($scope, $event, $client) {
  for my $key (qw(extra tags user contexts)) {
    my $values = $scope->$key or next;
    $event->{$key} = { ($event->{$key} // {})->%*, $values->%* };
  }

  _apply_feature_flags($scope, $event);

  $event->{level} = $scope->level if $scope->level;

  _apply_transaction_name($scope, $event);

  # A request set on the root span by the application, else the one served
  my $request = $scope->span && _root_request($scope->span);
  $event->{request} //= $request if $request;
  $event->{request} //= $scope->request->data->full($client->get_options)
    if $scope->request && $scope->request->data;

  # Errors are linked by the trace of the scope: of the active span, or the
  # propagation context. A copy, which hooks may change.
  my $contexts = $event->{contexts} // {};
  my $trace = Sentry::Internal::Scope::Trace::of_events(
    $scope,
    $client->get_options,
  );
  $event->{contexts} = {
    trace => { $trace->get_trace_context->%* },
    $contexts->%*,
  } if !$contexts->{trace};

  _apply_fingerprint($scope, $event);

  # Copies, so that before_send can't change the breadcrumbs of the scope
  $event->{breadcrumbs} = [
    ($event->{breadcrumbs} // [])->@*,
    map { +{ $_->%* } } $scope->breadcrumbs->@*,
  ];

  return $event;
}

# Events get the name of the root span (unless named already), renamed by
# set_transaction_name, or the one set without span, else the one a root
# span not recorded started with. The name of the scope may be stale: set
# on another scope than the one renaming the root span later.
sub _apply_transaction_name($scope, $event) {
  my $root = $scope->span && $scope->span->root_span;
  if ($root && $root->is_recording && length $root->get_name) {
    $event->{transaction} //= $root->get_name;
  } elsif (defined $scope->transaction_name) {
    $event->{transaction} = $scope->transaction_name;
  } elsif ($root && length $root->name) {
    $event->{transaction} //= $root->name;
  }
  return;
}

sub _root_request($span) {
  my $root = $span->root_span;
  return $root && $root->request;
}

sub _apply_fingerprint($scope, $event) {
  my $fingerprint = $event->{fingerprint} // [];
  $fingerprint = [$fingerprint] if ref $fingerprint ne 'ARRAY';

  my @merged = ($fingerprint->@*, $scope->fingerprint->@*);

  if (@merged) {
    $event->{fingerprint} = \@merged;
  } else {
    delete $event->{fingerprint};
  }
  return;
}

# The scope's values replace those of the event
sub _apply_feature_flags($scope, $event) {
  return if $scope->feature_flags->is_empty;
  $event->{contexts}{flags} = {
    ($event->{contexts}{flags} // {})->%*,
    $scope->feature_flags->to_context->%*,
  };
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::ToEvent - Internal: the data of a scope in an event

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::Scope/"apply_to_event"> does, and the step C<scope> of
L<Sentry::Internal::Client::EventPipeline>.

=head1 FUNCTIONS

=head2 apply

  Sentry::Internal::Scope::ToEvent::apply($scope, $event, $client);

Adds the data of the scope to the event (a hash) in place and returns it.

=cut
