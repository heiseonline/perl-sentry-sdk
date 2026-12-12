package Sentry::Internal::Integration::Template;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation                       ();
use Sentry::Instrumentation::Local                qw(local_value);
use Sentry::Internal::Integration::TemplateFrames qw(INLINE_TEMPLATE);
use Sentry::Internal::SpanStatus                  ();
use Sentry::Internal::Transport::ClientReports    qw(IGNORED);
use Sentry::Options                               ();

# Its wrappers sit between the application and the template engine: croak
# reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# Milliseconds a template included by another must take to be sent if
# nothing in it got a span (the option template_span_min_duration_ms): a
# page including a partial per row makes hundreds of spans that tell
# nothing but that the engine ran
has _min_include_duration => (
  is      => 'rw',
  default => sub { Sentry::Options->default('template_span_min_duration_ms') }
);

# Set while a template renders: the templates it renders in turn are
# included
our $In_template;    ## no critic (Variables::ProhibitPackageVars)

sub setup ($self, $client) {
  $self->_min_include_duration(
    $client->get_options->template_span_min_duration_ms);
  return;
}

# Templates from text, an array or a file handle have no file name
sub template_name ($class, $filename) {
  return defined $filename && !ref $filename ? $filename : INLINE_TEMPLATE;
}

# A span context naming the template only if the span is recorded:
# $describe digs the name out of the engine's object
# A template that cannot be named still gets its span
sub described_span ($class, $op, $describe) {
  return sub {
    +{ op => $op,
      description => Sentry::Instrumentation::guarded($describe) };
  };
}

# For the phases of a wrapper rendering a template (see
# Sentry::Integration::Base's patch): the state of the call, with the span
# of the template, active so that spans and errors of the code it calls
# (e.g. code refs in parameters, nested templates) belong to it. The
# phases after and finally are template_done and end_template.
sub start_template ($self, $instrumentation, $span_context) {
  my %state = (instrumentation => $instrumentation);
  return \%state if !$instrumentation->tracing;
  $state{included}  = $In_template;
  $state{rendering} = local_value(\$In_template, 1);
  $state{span}      = $instrumentation->start_active_span($span_context);
  return \%state;
}

sub template_done ($self, $context, $state, $outcome) {
  $self->_drop_if_quick($state->{span})
    if $state->{included} && $state->{span} && $outcome->has_returned;
  return;
}

sub end_template ($self, $context, $state, $outcome) {
  $state->{instrumentation}->end_span($state->{span}, $outcome);
  return;
}

# Like start_template and the phases after it, around $code, for the
# wrapper that cannot be phased (HTML::Template's new). $instrumentation
# is the integration's for the call, the other arguments as for
# Sentry::Instrumentation's in_span.
sub in_template_span ($self, $instrumentation, $span_context, $code) {
  return $code->(undef) if !$instrumentation->tracing;

  my $is_included = $In_template;
  my $returned    = !!0;
  return $instrumentation->in_active_span(
    $span_context,
    sub ($span) {
      local $In_template = 1;    ## no critic (Variables::ProhibitLocalVars)
      my $want = wantarray;
      my @result;
      if    ($want)         { @result = $code->($span) }
      elsif (defined $want) { $result[0] = $code->($span) }
      else                  { $code->($span) }
      $returned = !!1;
      return $want ? @result : $result[0];
    },
    sub ($span, $error, @) {
      $self->_drop_if_quick($span) if $is_included && $returned && $span;
    }
  );
}

# The phases of a wrapper that only renders a template in its span,
# described by $span_context_of->($integration, @args)
sub template_phases ($class, $span_context_of) {
  return {
    before => sub ($integration, $context, @args) {
      return $integration->start_template(
        $integration->instrumentation($context),
        $span_context_of->($integration, @args)
      );
    },
    after   => \&template_done,
    finally => \&end_template,
  };
}

# Counted as the spans ignore_spans drops: the client report reason
# ignored is for spans the SDK leaves out by its configuration
# (https://develop.sentry.dev/sdk/telemetry/client-reports/). Spans of
# templates that failed stay, and so do those something refers to:
# children, events, outgoing requests (see Sentry::Tracing::Span's drop).
sub _drop_if_quick ($self, $span) {
  my $min = $self->_min_include_duration;
  $span->drop(IGNORED)
    if $min > 0
    && $span->is_recording
    && $span->get_status ne Sentry::Internal::SpanStatus::ERROR->value
    && !$span->took_longer_than($min);
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::Template - Internal: base class of the
integrations of template engines

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What the
integrations of template engines (e.g.
L<Sentry::Integration::HTMLTemplate>,
L<Sentry::Integration::HTMLTemplatePro>) share: the span of a template and
its name, and the threshold below which templates included by another
are not sent (L<Sentry::SDK/"template_span_min_duration_ms">).

=cut
