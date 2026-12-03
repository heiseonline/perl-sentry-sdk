package Sentry::Tracing::Transaction;
use Sentry::Base 'Sentry::Tracing::Span';

# https://develop.sentry.dev/sdk/unified-api/tracing

use Sentry::Logger                      qw(logger);
use Sentry::Options                     ();
use Sentry::Scope                       ();
use Sentry::Tracing::PropagationContext ();
use Sentry::Tracing::SamplingMethod     ();
use Sentry::Transport::ClientReports    qw(BUFFER_OVERFLOW SAMPLE_RATE);

use constant _UNLABELED => '<unlabeled transaction>';

has _span_count    => 0;
has _dropped_spans => 0;                  # beyond max_spans
has sampled        => undef;
has context        => undef;
has name           => sub {_UNLABELED};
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

# The trace the transaction belongs to: the one of its isolation scope if it
# continues an incoming trace, else one of its own. Its sample_rand decides
# the sampling, and it holds the dynamic sampling context.
has propagation_context => sub ($self) {
  Sentry::Tracing::PropagationContext->new(
    exists $self->{trace_id} ? (trace_id => $self->{trace_id}) : ());
};
has trace_id => sub ($self) { $self->propagation_context->trace_id };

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
    contexts => {
      trace => {
        $self->get_trace_context->%*,
        dynamic_sampling_context =>
          $self->dynamic_sampling_context(Sentry::Scope->get_client),
      },
    },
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
  if (!defined $options->{traces_sample_rate}) {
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

  # sample_rand is in [0, 1), so a rate of 1 keeps every transaction. Being
  # the same for the whole trace, services with the same rate keep the
  # same traces.
  $self->sampled($self->propagation_context->sample_rand < $sample_rate);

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

# The dynamic sampling context of the trace, made from this transaction if
# it is the head of the trace. Names made from URLs are left out: they may
# carry ids and are no good for sampling rules. So is the placeholder of a
# transaction not yet named when the context is frozen.
sub dynamic_sampling_context ($self, $client) {
  return $self->propagation_context->freeze_dynamic_sampling_context(
    $client,
    defined $self->sample_rate
    ? (
      sample_rate => $self->sample_rate,
      sampled     => $self->sampled ? 'true' : 'false',
      )
    : (),
    ($self->source // '') ne 'url'
      && $self->name ne _UNLABELED ? (transaction => $self->name) : (),
  );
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

# Renamed by the application unless a source says otherwise. Integrations
# keep a custom name.
sub set_name ($self, $name, $source = 'custom') {
  return $self->name($name)->source($source);
}

1;
