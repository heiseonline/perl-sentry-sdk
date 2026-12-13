package Sentry::Internal::Tracing::PropagationContext;
use Sentry::Internal::Base -base;

use Exporter                                    qw(import);
use Sentry::Internal::Id::Span                  ();
use Sentry::Internal::Id::Trace                 ();
use Sentry::Internal::Random                    qw(random);
use Sentry::Internal::Text                      qw(truncate);
use Sentry::Result                              ();
use Sentry::Internal::Tracing::Baggage          qw(sentry_entries);
use Sentry::Internal::Tracing::SamplingCause    ();
use Sentry::Internal::Tracing::SamplingDecision ();
use Sentry::Internal::Tracing::SamplingMethod   ();
use Sentry::Internal::Value                     qw(is_fraction);

# https://develop.sentry.dev/sdk/foundations/trace-propagation/

# The trace of a unit of work (e.g. a request): errors without span are
# linked by it, root spans continuing it join it, outgoing requests
# propagate it.
has trace_id =>
  (is => 'lazy', default => sub { Sentry::Internal::Id::Trace->generate });

# Stands for the unit of work where no span does. Sentry copes with
# parents it never gets.
has span_id =>
  (is => 'lazy', default => sub { Sentry::Internal::Id::Span->generate });

# Of the incoming trace: the caller's span, its sampling decision and the
# rate it was sampled with (of its dynamic sampling context)
has 'parent_span_id';
has 'parent_sampled';
has 'parent_sample_rate';

# Decides the sampling of all root spans of the trace (sample_rand <
# sample_rate), so that services with the same rate keep or drop a trace
# together
has sample_rand => (is => 'rw', default => sub { _sample_rand(0, 1) });

# The dynamic sampling context, frozen once it has left the SDK (or came
# with the trace): every event of the trace must carry the same one
has _dynamic_sampling_context => (is => 'rw');

use constant _SAMPLE_RAND_PRECISION => 1_000_000;

# A header comes from anywhere: the detail shows its start
use constant _MAX_HEADER_DETAIL => 100;

# Of distributed tracing, see
# https://develop.sentry.dev/sdk/foundations/trace-propagation/
use constant {
  SENTRY_TRACE_HEADER => 'sentry-trace',
  BAGGAGE_HEADER      => 'baggage',
  TRACEPARENT_HEADER  => 'traceparent',
};

our @EXPORT_OK = qw(BAGGAGE_HEADER SENTRY_TRACE_HEADER TRACEPARENT_HEADER);

# Why an incoming trace is not continued
use constant {
  NO_HEADER      => 'no ' . SENTRY_TRACE_HEADER . ' header',
  INVALID_HEADER => 'invalid ' . SENTRY_TRACE_HEADER . ' header',
  FOREIGN_ORG    => 'trace of another organization',
};

# traceid-spanid[-sampled]; the ids are checked by their classes
use constant _SENTRY_TRACE => qr/\A\s*(\w+)-(\w+)(?:-([01]))?\s*\z/a;

# The context continuing the trace of incoming sentry-trace and baggage
# headers, or why there is none to continue: no or a malformed
# sentry-trace, or one of another organization. %args: sentry_trace,
# baggage, org_id (of this SDK), strict (strict_trace_continuation),
# trust_sampling (trust_incoming_sampling, default true).
sub from_incoming ($class, %args) {
  my $header = $args{sentry_trace};
  return Sentry::Result->fail(NO_HEADER) if !defined $header || $header eq '';
  my ($trace_id, $parent_span_id, $sampled) = $header =~ _SENTRY_TRACE;
  $trace_id       = Sentry::Internal::Id::Trace->parse($trace_id);
  $parent_span_id = Sentry::Internal::Id::Span->parse($parent_span_id);
  return Sentry::Result->fail(INVALID_HEADER,
    truncate($header, _MAX_HEADER_DETAIL))
    if !$trace_id || !$parent_span_id;

  # Baggage of another trace says nothing about this one
  my $baggage = sentry_entries($args{baggage});
  $baggage = {} if lc($baggage->{trace_id} // $trace_id) ne $trace_id;

  my ($incoming_org, $own_org) = ($baggage->{org_id}, $args{org_id});
  return Sentry::Result->fail(FOREIGN_ORG,
        'org_id '
      . ($incoming_org // 'unknown')
      . ', own '
      . ($own_org // 'unknown'))
    if !_continues_org($incoming_org, $own_org, $args{strict});

  # The caller's decision, sample_rand and dynamic sampling context are
  # all the sampling it would decide: this service becomes the head of it
  return Sentry::Result->ok(
    $class->new(trace_id => $trace_id, parent_span_id => $parent_span_id))
    if !($args{trust_sampling} // 1);

  my $self = $class->new(
    trace_id           => $trace_id,
    parent_span_id     => $parent_span_id,
    parent_sampled     => defined $sampled ? 0+ $sampled : undef,
    parent_sample_rate => is_fraction($baggage->{sample_rate})
    ? 0+ $baggage->{sample_rate}
    : undef,
  );
  my $incoming_rand = _valid_sample_rand($baggage->{sample_rand});
  $self->sample_rand($incoming_rand
      // _consistent_sample_rand($baggage->{sample_rate}, $self->parent_sampled)
  );

  # The head of the trace made the dynamic sampling context; it is passed
  # on as it is. Heads of older SDKs leave out sample_rand.
  $self->_dynamic_sampling_context({
    $baggage->%*,
    trace_id    => $trace_id->to_string,
    sample_rand => defined $incoming_rand
    ? $baggage->{sample_rand}
    : _format_sample_rand($self->sample_rand)
  })
    if _is_complete_dsc($baggage);
  return Sentry::Result->ok($self);
}

# Relay rejects the spans of a context without trace_id or valid
# public_key (its ProjectKey: 32 ASCII characters): sentry- baggage
# lacking either (e.g. a proxy's) is none, and the trace gets its own as
# if it came without. A trace_id of the baggage is that of the trace.
sub _is_complete_dsc ($baggage) {
  return
    defined $baggage->{trace_id}
    && ($baggage->{public_key} // '') =~ /\A[[:ascii:]]{32}\z/;
}

# The context continuing the trace of incoming headers, or why not: like
# from_incoming, with the headers of a request. Names are case-insensitive
# and may be given as CGI variables (HTTP_BAGGAGE); other variables of a
# CGI environment (e.g. SENTRY_TRACE) are no headers. A trace has one
# parent, but baggage may be split into several headers.
sub from_headers ($class, $headers, %args) {

  # Names differing in case only (or CGI's and HTTP's) give one list, in
  # the order of the names: never a choice by hash order
  my %incoming;
  for my $name (sort keys $headers->%*) {
    my $normalized = lc $name;
    $normalized =~ tr/_/-/ if $normalized =~ s/\Ahttp_//;
    next if $normalized ne SENTRY_TRACE_HEADER && $normalized ne BAGGAGE_HEADER;
    my $value = $headers->{$name};
    push $incoming{$normalized}->@*,
      grep {defined} ref $value eq 'ARRAY' ? $value->@* : $value;
  }
  my $baggage = $incoming{ +BAGGAGE_HEADER };

  return $class->from_incoming(
    %args,
    sentry_trace => ($incoming{ +SENTRY_TRACE_HEADER } // [])->[0],
    baggage      => $baggage && $baggage->@* ? join(',', $baggage->@*) : undef,
  );
}

# Traces of other organizations are not continued; with strict, neither
# are those whose organization is unknown on one side
sub _continues_org ($incoming, $own, $strict) {
  return !$strict if defined $incoming xor defined $own;
  return !defined $incoming || $incoming eq $own;
}

sub _valid_sample_rand ($rand) {
  return is_fraction($rand) && $rand < 1 ? 0+ $rand : undef;
}

# Without an incoming sample_rand, one that the incoming decision would
# have been made with
sub _consistent_sample_rand ($rate, $sampled) {
  return _sample_rand(0, 1) if !defined $sampled || !is_fraction($rate);
  return $sampled ? _sample_rand(0, $rate) : _sample_rand($rate, 1);
}

# Six decimal places, in [$low, $high) and below 1. An interval narrower
# than a step (e.g. a negative decision at rate 1) gets its closest value.
# Spec: foundations/trace-propagation/#propagated-random-value
sub _sample_rand ($low, $high) {
  my $step   = 1 / _SAMPLE_RAND_PRECISION;
  my $scaled = $low + random() * ($high - $low);
  my $rand   = int($scaled * _SAMPLE_RAND_PRECISION) / _SAMPLE_RAND_PRECISION;
  $rand += $step if $rand < $low;
  $rand -= $step while $rand >= $high && $rand - $step >= $low;
  return $rand < 1 ? $rand : 1 - $step;
}

sub _format_sample_rand ($rand) {
  return sprintf '%.6f', $rand;
}

# The ids are made on first use: before a fork, so that the child has the
# same ones
sub fix_ids ($self) {
  $self->$_ for qw(trace_id span_id sample_rand);
  return $self;
}

# Whether the trace came from elsewhere
sub is_continued ($self) {
  return defined $self->parent_span_id;
}

# The trace context of events while no span is active or tracing is disabled. Ids as plain strings: events
# are data for before_send and JSON encoders.
sub get_trace_context ($self) {
  return {
    trace_id => $self->trace_id->to_string,
    span_id  => $self->span_id->to_string,
    (
      $self->is_continued
      ? (parent_span_id => $self->parent_span_id->to_string)
      : ()
    ),
  };
}

# The decision outgoing requests pass on while no span is: the caller's,
# else none, which leaves it to the receiver. traces_sample_rate 0 decides
# every trace negatively; with a traces_sampler, only root spans are
# decided.
# Spec: foundations/trace-propagation/#spec-default-propagation
# Asked anew each time: a client initialized later with another rate
# decides from then on, though a dynamic sampling context frozen before
# keeps what it said.
sub outgoing_sampled ($self, $core) {
  my $sampled = $self->parent_sampled;
  return $sampled if defined $sampled;
  my $options = $core->get_options;
  return !!0
    if defined $options->traces_sample_rate
    && $options->traces_sample_rate == 0
    && !defined $options->traces_sampler;
  return undef;
}

# The value of the sentry-trace header
sub to_trace_parent ($self, $core) {
  my $sampled = $self->outgoing_sampled($core);
  return join '-', $self->trace_id, $self->span_id,
    defined $sampled ? ($sampled ? 1 : 0) : ();
}

# Of a trace without recorded span: tracing is disabled, or errors are
# captured outside of spans, e.g. before the root span. A caller's decision
# without dynamic sampling context goes into it as root spans inherit it
# (and as it is passed on while tracing is disabled), see
# https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#incoming-trace-without-dsc
sub dynamic_sampling_context ($self, $core) {
  my $sampled = $self->outgoing_sampled($core);
  return $self->freeze_dynamic_sampling_context($core,
    sample_rate => $core->get_options->traces_sample_rate)
    if !defined $sampled;

  # Its own decision goes into a context frozen before (e.g. an incoming
  # one without decision), as a root span's would
  $self->adopt_sampling_decision(
    Sentry::Internal::Tracing::SamplingDecision->of(
      $sampled, Sentry::Internal::Tracing::SamplingCause::TRACES_SAMPLE_RATE,
      0,        Sentry::Internal::Tracing::SamplingMethod->Rate,
    )
  ) if !defined $self->parent_sampled;
  my ($rate, $decision) = $sampled ? (1, 'true') : (0, 'false');
  return $self->freeze_dynamic_sampling_context(
    $core,
    sample_rate => $rate,
    sampled     => $decision
  );
}

# The sampling decision of a root span of the trace (see
# Sentry::Internal::Tracing::Sampling), unless it followed the incoming one, which
# the context then tells already. A context frozen before (e.g. the
# incoming one) gets the rate the root span was sampled with, so that
# Sentry extrapolates this service's spans with it, and its decision:
# sample_rand < sample_rate must tell sampled.
sub adopt_sampling_decision ($self, $decision) {
  my $frozen = $self->_dynamic_sampling_context or return;
  my $rate   = $decision->sample_rate;
  return
    if !defined $rate
    || $decision->sampling_method eq
    Sentry::Internal::Tracing::SamplingMethod->Inheritance;
  $frozen->{sample_rate} = "$rate";
  $frozen->{sampled}     = $decision->sampled ? 'true' : 'false';
  return;
}

# Frozen once made: a trace has one dynamic sampling context. Made by the
# client from the given values of the trace (e.g. its root span's
# sampling decision) unless the trace came with one.
sub freeze_dynamic_sampling_context ($self, $core, %trace) {
  my $frozen = $self->_dynamic_sampling_context;
  if (!$frozen) {
    $frozen = $core->dynamic_sampling_context(
      trace_id    => $self->trace_id,
      sample_rand => _format_sample_rand($self->sample_rand),
      %trace,
    );
    $self->_dynamic_sampling_context($frozen);
  }

  # Events carry it, and before_send must not change it for the others
  return { $frozen->%* };
}

# Of a trace whose root span here is not recorded: not sampled, also if
# frozen before as sampled (e.g. incoming, or before the root span was
# ignored), so that callees do not record spans whose parents never arrive.
# Frozen as %trace tells: other root spans of the trace share it.
sub not_sampled_dynamic_sampling_context ($self, $core, %trace) {
  return {
    $self->freeze_dynamic_sampling_context($core, %trace)->%*,
    sampled => 'false'
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::PropagationContext - Internal: the trace of a unit of work

=head1 SYNOPSIS

  my $context = Sentry::Internal::Tracing::PropagationContext->from_incoming(
    sentry_trace => $headers->{'sentry-trace'},
    baggage      => $headers->{baggage},
  )->value_or(sub (@) {
    Sentry::Internal::Tracing::PropagationContext->new;
  });

=head1 DESCRIPTION

Internal. The
L<propagation context|https://develop.sentry.dev/sdk/foundations/trace-propagation/>
of the isolation scope: the trace a unit of work (e.g. a request) belongs
to, continued from incoming C<sentry-trace> and C<baggage> headers or new.
Errors outside of spans carry it, root spans continuing it join it, and outgoing requests propagate it while no span is active or tracing
is disabled. It holds the dynamic sampling context of the trace, which is
frozen once it is used.
C<$core> is the C<Sentry::Internal::Client::Core> of the client in effect.

=head1 ATTRIBUTES

C<trace_id>, C<span_id>, C<parent_span_id>, C<parent_sampled> (the
incoming sampling decision, if any), C<parent_sample_rate> (the rate of the
incoming dynamic sampling context, if any) and C<sample_rand> (a random number in
[0, 1) the sampling decisions of the trace are based on).

=head1 METHODS

=head2 from_incoming

Continues the trace of incoming headers (C<sentry_trace>, C<baggage>), see
L</SYNOPSIS>; C<org_id> and C<strict> (C<strict_trace_continuation>)
decide whether a trace of another organization is continued. With a false
C<trust_sampling> (C<trust_incoming_sampling>), only the trace id and the
parent span are continued, none of the caller's sampling. Returns a
L<Sentry::Result>: the context, or why there is no trace to
continue, one of the constants C<NO_HEADER>, C<INVALID_HEADER> and
C<FOREIGN_ORG>.

=head2 from_headers

  my $context = Sentry::Internal::Tracing::PropagationContext->from_headers(
    { 'Sentry-Trace' => $trace, HTTP_BAGGAGE => $baggage }, org_id => $org_id);

L</from_incoming> with the headers of a request: names in any case, also
as CGI variables; several C<baggage> headers are joined.

=head2 fix_ids

Makes the ids now instead of on first use, e.g. before a fork, so that the
child has the same ones. Returns the context.

=head2 is_continued

Whether the trace came with incoming headers.

=head2 get_trace_context

The trace context for events.

=head2 outgoing_sampled

  my $sampled = $propagation->outgoing_sampled($core);

The sampling decision passed on while no span is: the incoming one, a
negative one with a C<traces_sample_rate> of C<0> (and no
C<traces_sampler>), else undef, which leaves it to the receiver.

=head2 to_trace_parent

  my $sentry_trace = $propagation->to_trace_parent($core);

The C<sentry-trace> header value, with L</outgoing_sampled>.

=head2 freeze_dynamic_sampling_context

  my $context = $propagation->freeze_dynamic_sampling_context($core,
    sample_rate => 0.5, sampled => 'true');

The dynamic sampling context of the trace. If the trace came without one
(or with C<sentry-> baggage lacking a valid C<trace_id> or C<public_key>),
the core of the client makes it from the given values when it is first needed, and it
stays the same from then on.

=head2 not_sampled_dynamic_sampling_context

  my $context = $propagation->not_sampled_dynamic_sampling_context($core,
    sample_rate => 0.5);

The same, but not sampled (C<sampled> C<false>) even if it was frozen as
sampled: of a trace whose root span is not recorded here, e.g. as it was
ignored, so that the services called do not record spans whose parents
never arrive. The frozen context itself is left as it is.

=head2 adopt_sampling_decision

  $propagation->adopt_sampling_decision($decision);

Takes the decision of a root span (a
L<Sentry::Internal::Tracing::SamplingDecision>) into
a frozen dynamic sampling context, e.g. the incoming one: its sample rate
and whether it is sampled, so that C<sample_rand> and rate still tell the
decision (see
L<footnote 4|https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#dsc-specification>).
A root span following the incoming decision leaves the context alone.
This deviates on purpose from
L<freezing|https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#freezing-dsc>,
see L<Sentry::SDK/"traces_sampler">.

=head2 dynamic_sampling_context

  my $context = $propagation->dynamic_sampling_context($core);

The same for a trace without recorded span, with the C<traces_sample_rate>
of the client's options as sample rate, or L</outgoing_sampled> as root spans
inherit a decision: sample rate C<1> and C<sampled> C<true>, or C<0> and
C<false>.

=cut
