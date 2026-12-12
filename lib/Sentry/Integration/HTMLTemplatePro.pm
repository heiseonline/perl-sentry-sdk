package Sentry::Integration::HTMLTemplatePro;
use Sentry::Internal::Base 'Sentry::Internal::Integration::Template';

use Scalar::Util                                  qw(reftype);
use Sentry::Internal::Integration::TemplateFrames qw(RENDER_OP);

sub origin ($self) {'auto.template.html_template_pro'}

# Unlike HTML::Template, new() only takes the options: output() reads,
# parses and renders the template in C, and renders loops itself
sub install ($self) {
  $self->patch(
    'HTML::Template::Pro',
    'HTML::Template::Pro',
    'output',
    sub ($integration, $context, $orig, $template, @args) {
      return $integration->in_template_span(
        $integration->instrumentation($context),
        $integration->described_span(
          RENDER_OP, sub { _name_of_template($template) }
        ),
        sub { $orig->($template, @args) }
      );
    }
  );

  return;
}

# The object is the hash of options
sub _name_of_template ($template) {
  return __PACKAGE__->template_name(
    (reftype $template // '') eq 'HASH' ? $template->{filename} : undef);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::HTMLTemplatePro - Spans for HTML::Template::Pro

=head1 DESCRIPTION

Enabled by default. Records C<output> of L<HTML::Template::Pro> as span with
op C<template.render>, named after the template file (C<filename> of
C<new>), or C<< <inline> >> for templates from text, an array or a file
handle. HTML::Template::Pro reads, parses and renders the template in
C<output>, so the span covers all of it. Template content and parameters
are never recorded; return values and errors are unchanged.

HTML::Template::Pro reports errors in templates as warnings and renders
what it can, without dying, and tells no line but a position: unlike
L<Sentry::Integration::HTMLTemplate>, it adds no frame of the template to
stack traces and has no attribute C<fix_stacktrace>.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin
C<auto.template.html_template_pro> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
