package Sentry::Integration::TemplateToolkit;
use Sentry::Base 'Sentry::Integration::Base';

use Scalar::Util  qw(blessed);
use Sentry::Scope ();

use constant _INLINE => '<inline>';

# Set while Template::Service->process records a template: the context then
# renders it as compiled document, which must not get a second span.
# Dynamically scoped, and reset for everything the context renders, so that
# it holds for that one call only.
our $Service_records_document;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {

  # What Template->process renders with. Its span also covers loading and
  # compiling the template, which fail before the context renders anything.
  $self->patch(
    'Template::Service',
    'Template::Service',
    'process',
    sub ($integration, $orig, $service, $template, @args) {
      local $Service_records_document = 1;    ## no critic (Variables::ProhibitLocalVars)

      return $integration->_render(
        _description($template),
        sub ($span) {

          # Returns the output, or undef and sets error instead of dying.
          # A scalar in any context.
          my $output = $orig->($service, $template, @args);
          Sentry::Integration::Base::guarded(
            sub { $span->status('internal_error') })
            if $span && !defined $output;
          return $output;
        },
      );
    }
  );

  # INCLUDE, PROCESS and WRAPPER, and the PRE_PROCESS, POST_PROCESS and
  # WRAPPER templates of the configuration
  $self->patch(
    'Template::Context',
    'Template::Context',
    'process',
    sub ($integration, $orig, $context, $templates, @args) {
      my $recorded
        = $Service_records_document
        && ref $templates
        && ref $templates ne 'ARRAY';
      local $Service_records_document = 0;    ## no critic (Variables::ProhibitLocalVars)
      return $orig->($context, $templates, @args) if $recorded;

      return $integration->_render(_description($templates),
        sub ($) { $orig->($context, $templates, @args) });
    }
  );

  return;
}

# Renders in a span of the template, so that spans and errors of the code it
# calls (nested templates, plugins, database queries) belong to it
sub _render ($self, $description, $code) {
  return $code->(undef) if !$self->tracing || !Sentry::Scope->get_active_span;

  return Sentry::Scope->with_scope(sub ($scope) {
    return $self->in_span(
      { op => 'template.render', description => $description },
      sub ($span) {
        $scope->set_span($span) if $span;
        return $code->($span);
      },
      sub ($span, $error, @) {

        # [% STOP %] ends rendering by an exception, successfully
        $span->status('ok') if $span && _is_stop($error);
      },
    );
  });
}

sub _is_stop ($error) {
  return
       blessed $error
    && $error->isa('Template::Exception')
    && $error->type eq 'stop';
}

# Names of templates, never their content. Compiled templates keep the name
# they were loaded by; text and file handles have none.
sub _description ($templates) {
  return join ', ', map { _description($_) } $templates->@*
    if ref $templates eq 'ARRAY';
  return $templates if defined $templates && !ref $templates;

  return _INLINE
    if !blessed $templates || !$templates->isa('Template::Document');

  my $name = $templates->name;
  return
    defined $name
    && $name !~ /\Ainput (?:text|file handle)\z/ ? $name : _INLINE;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::TemplateToolkit - Spans for Template Toolkit

=head1 DESCRIPTION

Enabled by default. Records rendering of L<Template> (Template Toolkit)
templates as spans with op C<template.render>, named after the template
(usually its path relative to C<INCLUDE_PATH>), or C<< <inline> >> for
template text and file handles. Template content is never recorded.

Every C<< Template->process >> (precisely: L<Template::Service>C<< ->process >>)
gets a span, which includes loading and compiling the template. Templates it
renders in turn (C<INCLUDE>, C<PROCESS>, C<WRAPPER>, and the C<PRE_PROCESS>,
C<POST_PROCESS> and C<WRAPPER> templates of the configuration) get child
spans, also C<BLOCK>s; C<MACRO>s do not. This covers
L<CGI::Application::Plugin::TT> and other code rendering through
L<Template> or L<Template::Service>.

Each of these spans counts against L<Sentry::SDK/"max_spans">: a loop
including a template or block for each of 1000 rows uses up the default
limit, and later spans of the transaction (e.g. database queries) are
dropped. Raise C<max_spans> for such pages.

A template that fails gets status C<internal_error>, also if a C<TRY>
around it catches the error. C<[% STOP %]> is no failure. Return values and
errors of Template Toolkit are unchanged.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
