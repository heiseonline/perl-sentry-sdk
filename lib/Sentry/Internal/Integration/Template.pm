package Sentry::Internal::Integration::Template;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation                       qw(guarded);
use Sentry::Internal::Integration::TemplateFrames qw(INLINE_TEMPLATE);

# Its wrappers sit between the application and the template engine: croak
# reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# Templates from text, an array or a file handle have no file name
sub template_name ($class, $filename) {
  return defined $filename && !ref $filename ? $filename : INLINE_TEMPLATE;
}

# A span context naming the template only if the span is recorded:
# $describe digs the name out of the engine's object
sub described_span ($class, $op, $describe) {
  return sub { +{ op => $op, description => guarded($describe) } };
}

# Renders in a span of the template, active so that spans and errors of
# the code it calls (e.g. code refs in parameters, nested templates)
# belong to it. Arguments as for Sentry::Instrumentation's in_span.
sub in_template_span ($self, $span_context, $code, $on_finish = undef) {
  return $self->instrumentation->in_active_span($span_context, $code,
    $on_finish);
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
its name.

=cut
