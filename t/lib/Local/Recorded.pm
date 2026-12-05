package Local::Recorded;
use Sentry::Base;

use Exporter 'import';
use Sentry::Scope;

our @EXPORT_OK = qw(breadcrumbs recorded_spans spans_of);

# What the integration tests compare of what the SDK recorded

# Copies of the breadcrumbs of the isolation scope, timestamps included:
# freeze the clock (Sentry::Test::Clock) to compare them whole
sub breadcrumbs () {
  return [map { +{%$_} } Sentry::Scope->get_isolation_scope->breadcrumbs->@*];
}

# The spans of the transaction (an event) as [op, description, status,
# origin, parent's description], in the order they were started
sub spans_of ($transaction) {
  my %description_of
    = map { ($_->{span_id} => $_->{description}) } $transaction->{spans}->@*;
  $description_of{ $transaction->{contexts}{trace}{span_id} } = 'transaction';

  return [
    map { [
      $_->@{qw(op description status origin)},
      $description_of{ $_->{parent_span_id} }
    ] } $transaction->{spans}->@*
  ];
}

# Runs $code in a transaction and returns the spans it recorded (see
# spans_of), followed by what $code returned. The client's transport must
# keep what it sends, e.g. a Sentry::Transport::Memory (as with
# Sentry::Test).
sub recorded_spans ($code) {
  my $transaction = Sentry::Scope->get_current_scope->start_transaction(
    { name => 'GET /', op => 'http.server' });
  my @result = Sentry::Scope->with_scope(sub ($scope) {
    $scope->set_span($transaction);
    return $code->();
  });
  $transaction->finish;

  my $sent = Sentry::Scope->get_client->transport->transactions->[-1];
  return [spans_of($sent), @result];
}

1;
