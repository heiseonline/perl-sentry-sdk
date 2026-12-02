package Sentry::Tracing::Transaction;
use Mojo::Base 'Sentry::Tracing::Span', -signatures;

# https://develop.sentry.dev/sdk/unified-api/tracing

use Sentry::Logger  qw(logger);
use Sentry::Options ();

has _hub        => undef;
has _span_count => 0;
has sampled     => undef;
has context     => undef;
has name        => '<unlabeled transaction>';
has spans       => sub { [] };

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

  return unless $self->sampled;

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
    type            => 'transaction',
  );

  $self->_hub->capture_event(\%transaction);
}

sub _descendants ($self, $span) {
  return map { ($_, $self->_descendants($_)) } $span->spans->@*;
}

# Called by Sentry::Tracing::Span when it starts a child
sub _record_span ($self) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  if ($self->_span_count >= $self->max_spans) {
    logger->log('Not recording span, max_spans reached', 'Tracing');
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
