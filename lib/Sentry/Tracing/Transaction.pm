package Sentry::Tracing::Transaction;
use Sentry::Base 'Sentry::Tracing::Span';

# https://develop.sentry.dev/sdk/unified-api/tracing

use Scalar::Util                        qw(blessed looks_like_number);
use Sentry::Logger                      qw(logger);
use Sentry::Options                     ();
use Sentry::Scope                       ();
use Sentry::Tracing::PropagationContext ();
use Sentry::Tracing::SamplingMethod     ();
use Sentry::Transport::ClientReports
  qw(BACKPRESSURE BUFFER_OVERFLOW SAMPLE_RATE);
use Sentry::Try  qw(try_catch);
use Sentry::Util qw(without_empty);

use constant _UNLABELED => '<unlabeled transaction>';

has _span_count    => 0;
has _dropped_spans => 0;                  # beyond max_spans
has sampled        => undef;
has name           => sub {_UNLABELED};
has spans          => sub { [] };

# Request data set by the application, sent instead of the one of the
# request served
has request => undef;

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

# Why it is not sampled, for the client reports
has _unsampled_reason => SAMPLE_RATE;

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
  return if !$client->is_tracing_enabled;

  my $reason = $self->_unsampled_reason;
  $client->record_lost_event($reason, 'transaction');
  $client->record_lost_event($reason,
    span => 1 + $self->_span_count + $self->_dropped_spans);
  return;
}

# Sets sampled, sample_rate and sampling_method from the options of the
# client and the sampling context (parent_sampled: the decision of an
# incoming trace). As in sentry-python, traces_sampler takes precedence
# over the parent's decision, which takes precedence over
# traces_sample_rate. Under backpressure, the rate is divided by
# 2**$downsample_factor (see Sentry::Client::Monitor); a decision forced
# via the transaction context stays.
sub decide_sampling ($self, $options, $sampling_context, $downsample_factor = 0)
{

  # Tracing is disabled
  if (!Sentry::Options->is_tracing_enabled($options)) {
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
  if (my $sampler = $options->{traces_sampler}) {
    $sample_rate = _sampler_rate(
      $sampler,
      {
        $sampling_context->%*,
        transaction_context => $self->_sampling_transaction_context(
          $sampling_context->{parent_sampled}
        ),
      }
    );
    $self->sampling_method(Sentry::Tracing::SamplingMethod->Sampler);
  } elsif (defined $sampling_context->{parent_sampled}) {
    $sample_rate = $sampling_context->{parent_sampled} ? 1 : 0;
    $self->sampling_method(Sentry::Tracing::SamplingMethod->Inheritance);
  } else {
    $sample_rate = $options->{traces_sample_rate};
    $self->sampling_method(Sentry::Tracing::SamplingMethod->Rate);
  }

  if (!$sample_rate) {
    $self->sample_rate($sample_rate);
    logger->log(
      'Discarding transaction because a negative sampling decision was inherited, traces_sampler returned 0 or traces_sample_rate is 0',
      'Tracing'
    );
    $self->sampled(0);
    return $self;
  }

  # The rate of the dynamic sampling context, as in sentry-python
  my $downsampled = $sample_rate / 2**$downsample_factor;
  $self->sample_rate($downsampled);

  # sample_rand is in [0, 1), so a rate of 1 keeps every transaction. Being
  # the same for the whole trace, services with the same rate keep the
  # same traces.
  my $sample_rand = $self->propagation_context->sample_rand;
  $self->sampled($sample_rand < $downsampled);

  if (!$self->sampled) {

    # Like sentry-python 3: backpressure only where the rate alone would
    # have kept it
    if ($sample_rand < $sample_rate) {
      logger->log('Discarding transaction because of backpressure', 'Tracing');
      $self->_unsampled_reason(BACKPRESSURE);
      return $self;
    }
    logger->log(
      "Discarding transaction because it's not included in the random sample (sampling rate = $downsampled)",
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

# What traces_sampler gets of the transaction, as sentry-python's
# transaction_context
sub _sampling_transaction_context ($self, $parent_sampled) {
  return without_empty({
    name           => $self->name,
    op             => $self->op,
    source         => $self->source,
    origin         => $self->origin,
    parent_sampled => $parent_sampled,
    $self->_ids,
  });
}

# The rate traces_sampler returns: a number from 0 to 1 or a boolean. Like
# sentry-python, anything else (undef included) samples nothing, with a
# warning. Errors of the application's sampler sample nothing either.
sub _sampler_rate ($sampler, $sampling_context) {
  my $rate = try_catch(
    sub { scalar $sampler->($sampling_context) },
    sub ($error) {
      logger->error("traces_sampler failed, not sampling: $error");
      return 0;
    }
  );
  $rate = $$rate ? 1 : 0 if blessed $rate && $rate->isa('JSON::PP::Boolean');
  $rate = 0 if defined $rate && !ref $rate && $rate eq '';    # Perl's false
  return 0+ $rate
    if defined $rate
    && !ref $rate
    && looks_like_number($rate)
    && $rate >= 0
    && $rate <= 1;

  logger->warn('traces_sampler returned no number from 0 to 1 or boolean,'
      . ' not sampling: '
      . ($rate // 'undef'));
  return 0;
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

# Called by Sentry::Tracing::Span when it starts a child: whether to keep
# it. Those of an unsampled transaction are only counted, for the client
# reports: it is never sent.
sub _record_span ($self) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  if (defined $self->sampled && !$self->sampled) {
    $self->_span_count($self->_span_count + 1);
    return 0;
  }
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

=encoding utf8

=head1 NAME

Sentry::Tracing::Transaction - The root span of a unit of work, sent to Sentry with its spans

=head1 SYNOPSIS

  my $transaction = Sentry::SDK->start_transaction({
    name => 'nightly import',
    op   => 'task',
  });
  Sentry::SDK->get_current_scope->set_span($transaction);

  my $span = $transaction->start_child({ op => 'db.sql.query' });
  ...
  $span->finish;

  $transaction->finish;

=head1 DESCRIPTION

A transaction is a L<Sentry::Tracing::Span> that represents a whole unit of
work, e.g. a request or a job, and is sent to Sentry with its child spans
when it finishes. The framework integrations start and finish one per
request; start your own with L<Sentry::SDK/"start_transaction"> for jobs and
scripts.

Whether it is sampled is decided when it starts: by an incoming trace's
sampling decision, else by L<Sentry::SDK/"traces_sample_rate">. Without
that option (tracing disabled) no transaction is sent, but the
integrations work as usual. The spans of an unsampled transaction are
created as usual, but neither kept nor sent; they are only counted for
the client reports.

=head1 ATTRIBUTES

Those of L<Sentry::Tracing::Span>, and:

=head2 name

The name Sentry groups transactions by, e.g. C<GET /users/:id>. Defaults to
C<< <unlabeled transaction> >>. See L</set_name>.

=head2 source

How the name was made, see
L<transaction sources|https://develop.sentry.dev/sdk/data-model/event-payloads/transaction/#transaction-annotations>:
C<custom>, C<url>, C<route>, C<view>, C<component> or C<task>. Names from
URLs (C<url>) may be grouped by Sentry and are kept out of the dynamic
sampling context.

=head2 sampled

Whether the transaction is sampled. A sampled one may still be dropped,
e.g. by L<Sentry::SDK/"ignore_transactions"> or
L<Sentry::SDK/"before_send_transaction">. Passing it to
L<Sentry::SDK/"start_transaction"> forces the decision, also against an
incoming trace's, while tracing is enabled.

=head1 METHODS

Those of L<Sentry::Tracing::Span>, and:

=head2 set_name

  $transaction->set_name('GET /users/:id', 'route');

Sets L</name> and L</source> (default C<custom>). Returns the transaction.
L<Sentry::SDK/"set_transaction_name"> renames the transaction of the
current request.

=head2 finish

  my $event_id = $transaction->finish;

Ends the transaction and sends it with its finished descendant spans, in
the scopes it was started in (so that their data applies even if it
finishes in a callback running in other scopes). Unfinished spans are left
out. Returns the event id if it was sent, else C<undef> or an empty list
(not sampled, dropped, or already finished).

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 decide_sampling

Makes the sampling decision from the client options and the sampling
context, see L<Sentry::SDK/"start_transaction">.

=head2 dynamic_sampling_context

The dynamic sampling context of the trace, frozen when first asked for.

=head2 transaction

Returns the transaction itself, as the transaction of the root span.

=head2 sample_rate, sampling_method, max_spans, propagation_context, isolation_scope, scope

Data of the sampling decision, the span limit, the trace, and the scopes it
is sent in.

=head2 request

  $transaction->request({ url => 'https://example.com/' });

Request data the transaction and the events in it are sent with, instead
of the request the framework integrations serve.

=head1 SEE ALSO

L<Sentry::SDK/"start_transaction">, L<Sentry::Tracing::Span>

=cut
