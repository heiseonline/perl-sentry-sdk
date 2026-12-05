package Local::Recorded;
use Sentry::Base;

use Exporter 'import';
use List::Util   qw(all);
use Scalar::Util qw(looks_like_number);
use Sentry::Scope;
use Test::More ();

our @EXPORT_OK = qw(breadcrumbs recorded_spans spans_of);

# What the integration tests compare of what the SDK recorded

# The breadcrumbs of the isolation scope, without their timestamps, which
# must be numbers
sub breadcrumbs () {
  my @crumbs
    = map { +{%$_} } Sentry::Scope->get_isolation_scope->breadcrumbs->@*;
  my @timestamps = map { delete $_->{timestamp} } @crumbs;
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  Test::More::ok((all { looks_like_number($_) } @timestamps),
    'the breadcrumbs have timestamps');
  return \@crumbs;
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
