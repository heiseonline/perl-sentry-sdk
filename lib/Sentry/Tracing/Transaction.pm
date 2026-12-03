package Sentry::Tracing::Transaction;
use Sentry::Base 'Sentry::Tracing::Span';

# https://develop.sentry.dev/sdk/unified-api/tracing

use Sentry::Logger                   qw(logger);
use Sentry::Options                  ();
use Sentry::Scope                    ();
use Sentry::Tracing::SamplingMethod  ();
use Sentry::Transport::ClientReports qw(BUFFER_OVERFLOW SAMPLE_RATE);
use Sentry::Util                     qw(random);

has _span_count    => 0;
has _dropped_spans => 0;                           # beyond max_spans
has sampled        => undef;
has context        => undef;
has name           => '<unlabeled transaction>';
has spans          => sub { [] };

# How the name was made (url, route, view, component, task, custom), so that
# Sentry knows whether it may group names by their URL
has source => undef;

# The scopes it was started in, to be sent in them: it may end in a callback
# running in other scopes. Released when it ends, as the scope usually holds
# the transaction as span.
has [qw(isolation_scope scope)];

# Bounds the memory of long running transactions, e.g. a batch job running
# thousands of queries
has max_spans => sub { Sentry::Options->default('max_spans') };

# How the sampling decision was made (see Sentry::Tracing::SamplingMethod)
# and with which rate, for the dynamic sampling context
has sample_rate     => undef;
has sampling_method => undef;

sub finish ($self) {
  return if defined $self->timestamp;
  $self->SUPER::finish();

  my ($isolation, $scope) = ($self->isolation_scope, $self->scope);
  $self->isolation_scope(undef)->scope(undef);
  return $self->_record_unsampled unless $self->sampled;

  Sentry::Scope->get_client->record_lost_event(BUFFER_OVERFLOW,
    span => $self->_dropped_spans)
    if $self->_dropped_spans;

  my @spans      = $self->_descendants($self);
  my @finished   = grep { defined $_->timestamp } @spans;
  my $unfinished = @spans - @finished;

  # Sentry rejects spans without end timestamp
  logger->log("Dropping $unfinished unfinished spans", 'Tracing')
    if $unfinished;

  my %transaction = (
    contexts        => { trace => $self->get_trace_context(), },
    spans           => \@finished,
    start_timestamp => $self->start_timestamp,
    tags            => $self->tags,
    timestamp       => $self->timestamp,
    transaction     => $self->name,
    request         => $self->request,
    (
      defined $self->source
      ? (transaction_info => { source => $self->source })
      : ()
    ),
    type => 'transaction',
  );

  return Sentry::Scope->get_current_scope->capture_event(\%transaction)
    if !$isolation || !$scope;
  return Sentry::Scope->use_scopes($isolation, $scope,
    sub { $scope->capture_event(\%transaction) });
}

# Like sentry-python, only while tracing is enabled: Relay extracts a span
# from every transaction, so it counts as one more
sub _record_unsampled ($self) {
  my $client = Sentry::Scope->get_client;
  return if !defined $client->get_options->{traces_sample_rate};

  $client->record_lost_event(SAMPLE_RATE, 'transaction');
  $client->record_lost_event(SAMPLE_RATE,
    span => 1 + $self->_descendants($self));
  return;
}

# Sets sampled, sample_rate and sampling_method from the options of the
# client and the sampling context (parent_sampled: the decision of an
# incoming trace)
sub decide_sampling ($self, $options, $sampling_context) {

  # Tracing is disabled
  if (!$options->{traces_sample_rate}) {
    $self->sampled(0);
    return $self;
  }

  # The user forced a sampling decision via the transaction context
  if (defined $self->sampled) {
    $self->sampling_method(Sentry::Tracing::SamplingMethod->Explicit);
    $self->sample_rate($self->sampled ? 1 : 0);
    return $self;
  }

  my $sample_rate;
  if (defined $sampling_context->{parent_sampled}) {
    $sample_rate = $sampling_context->{parent_sampled} ? 1 : 0;
    $self->sampling_method(Sentry::Tracing::SamplingMethod->Inheritance);
  } else {
    $sample_rate = $options->{traces_sample_rate};
    $self->sampling_method(Sentry::Tracing::SamplingMethod->Rate);
  }
  $self->sample_rate($sample_rate);

  if (!$sample_rate) {
    logger->log(
      'Discarding transaction because a negative sampling decision was inherited or traces_sample_rate is 0',
      'Tracing'
    );
    $self->sampled(0);
    return $self;
  }

  # random() is in [0, 1), so a rate of 1 keeps every transaction
  $self->sampled(random() < $sample_rate);

  if (!$self->sampled) {
    logger->log(
      "Discarding transaction because it's not included in the random sample (sampling rate = $sample_rate)",
      'Tracing',
    );
    return $self;
  }

  logger->log(
    sprintf(
      'Starting %s transaction - %s',
      $self->op // '(unknown op)',
      $self->name
    ),
    'Tracing',
  );
  return $self;
}

sub _descendants ($self, $span) {
  return map { ($_, $self->_descendants($_)) } $span->spans->@*;
}

# Called by Sentry::Tracing::Span when it starts a child
sub _record_span ($self) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  if ($self->_span_count >= $self->max_spans) {
    logger->log('Not recording span, max_spans reached', 'Tracing');
    $self->_dropped_spans($self->_dropped_spans + 1);
    return 0;
  }

  $self->_span_count($self->_span_count + 1);
  return 1;
}

# Storing $self in an attribute would make every transaction leak
sub transaction ($self, @) {
  return $self;
}

sub set_name ($self, $name) {
  $self->name($name);
}

1;
