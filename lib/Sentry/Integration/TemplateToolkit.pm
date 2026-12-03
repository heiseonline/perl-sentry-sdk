package Sentry::Integration::TemplateToolkit;
use Sentry::Base 'Sentry::Integration::Base';

use Scalar::Util  qw(blessed);
use Sentry::Scope ();
use Sentry::Try   qw(try_catch);

sub origin ($self) {'auto.template.template_toolkit'}

has included_templates => 1;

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
      return $orig->($context, $templates, @args)
        if $recorded
        || !$integration->included_templates
        || !$integration->_is_recording;

      my ($files, $resolved) = _resolve($context, $templates);
      return $orig->($context, $templates, @args) if $files && !$files->@*;

      # A template that cannot be loaded fails again in $orig, in its span
      return $integration->_render(
        $files ? _description($files) : _description($templates),
        sub ($) { $orig->($context, $resolved // $templates, @args) }
      );
    }
  );

  return;
}

# Renders in a span of the template, so that spans and errors of the code it
# calls (nested templates, plugins, database queries) belong to it
sub _render ($self, $description, $code) {
  return $code->(undef) if !$self->_is_recording;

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

sub _is_recording ($self) {
  return $self->tracing && Sentry::Scope->get_active_span;
}

# Compiles $templates as Template::Context->process would, and returns the
# compiled template files (BLOCKs get no span, like partials elsewhere) and
# what to render instead of $templates, so that they are not loaded twice.
# BLOCKs stay as they were given: passed compiled, a BLOCK would lose its
# name, which `component.name` shows. Returns nothing if a template cannot be loaded.
sub _resolve ($context, $templates) {
  my $list     = ref $templates eq 'ARRAY';
  my @given    = $list ? $templates->@* : $templates;
  my @compiled = try_catch(
    sub {
      map { $context->template($_) } @given;
    },
    sub ($) { () }
  ) or return;

  my (@files, @resolved);
  for my $i (keys @given) {
    my $is_block = _is_block($given[$i], $compiled[$i]);
    push @files,    $compiled[$i] if !$is_block;
    push @resolved, $is_block ? $given[$i] : $compiled[$i];
  }

  return (\@files, $list ? \@resolved : $resolved[0]);
}

# BLOCKs are code; those of the BLOCKS configuration given as text compile
# to documents without a name
sub _is_block ($given, $compiled) {
  return ref $compiled eq 'CODE'
    || (!ref $given && _description($compiled) eq _INLINE);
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
gets a span, which includes loading and compiling the template. Template
files it renders in turn (C<INCLUDE>, C<PROCESS>, C<WRAPPER>, and the
C<PRE_PROCESS>, C<POST_PROCESS> and C<WRAPPER> templates of the
configuration) get child spans. C<BLOCK>s do not, wherever they are defined
(in the template, in another one, or in the C<BLOCKS> configuration), nor do
C<MACRO>s: like partials elsewhere, a span marks a file, and a loop
rendering a block for each of 1000 rows does not use up
L<Sentry::SDK/"max_spans">. A loop including a template file for each row
still does; disable L</"included_templates"> for such pages, or raise
C<max_spans>. Loading and compiling an included file counts towards the
template including it: whether a name is a file is known only once it is
loaded. This covers L<CGI::Application::Plugin::TT> and other code
rendering through L<Template> or L<Template::Service>.

A template that fails gets status C<internal_error>, also if a C<TRY>
around it catches the error. C<[% STOP %]> is no failure. Return values and
errors of Template Toolkit are unchanged.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 included_templates

Record the template files a template renders as child spans. Default: 1.
With 0, only the templates rendered by C<< Template->process >> get spans:

  Sentry::SDK->init({
    integrations =>
      [Sentry::Integration::TemplateToolkit->new(included_templates => 0)],
  });

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.template.template_toolkit> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
