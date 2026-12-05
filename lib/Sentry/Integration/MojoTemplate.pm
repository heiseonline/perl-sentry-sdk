package Sentry::Integration::MojoTemplate;
use Sentry::Base 'Sentry::Integration::Base';

use File::Basename                      qw(basename);
use File::Spec                          ();
use Hash::Util::FieldHash               qw(fieldhash);
use Scalar::Util                        qw(blessed);
use Sentry::Integration::TemplateFrames qw(template_file);
use Sentry::Scope                       ();
use Sentry::Stacktrace                  ();
use Sentry::Stacktrace::Registry        ();

sub origin ($self) {'auto.template.mojo_template'}

has fix_stacktrace => 1;

use constant _INLINE => '<inline>';

# Of templates not named by the application
use constant _DEFAULT_NAME => 'template';

# Set while Mojo::Template->render records a template: the process call it
# makes on that template must not get a second span
our $Rendering;    ## no critic (Variables::ProhibitPackageVars)

# The file a template was read from by render_file, kept for the renders of
# the compiled template (the renderer caches it)
fieldhash my %Path_of;

# Of the templates being rendered (an error in an included template has the
# including ones on its stack): the file of each, by the name its code has
my %Path_by_name;

sub install ($self) {

  # What the renderer renders template files with. Read here, not by the SDK:
  # no other file is taken for a template's source.
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'render_file',
    sub ($integration, $orig, $mojo_template, $path, @args) {
      Sentry::Integration::Base::guarded(sub {
        $Path_of{$mojo_template} = File::Spec->rel2abs($path);
      });
      return $orig->($mojo_template, $path, @args);
    }
  );

  # Its span also covers parsing
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'render',
    sub ($integration, $orig, $mojo_template, @args) {
      local $Rendering = $mojo_template;    ## no critic (Variables::ProhibitLocalVars)
      return $integration->_in_template_span($mojo_template,
        sub { $orig->($mojo_template, @args) });
    }
  );

  # What renders templates compiled before, e.g. those the renderer cached
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'process',
    sub ($integration, $orig, $mojo_template, @args) {
      my $recorded = $Rendering && $Rendering == $mojo_template;
      local $Rendering = undef;    ## no critic (Variables::ProhibitLocalVars)
      return $orig->($mojo_template, @args) if $recorded;

      return $integration->_in_template_span($mojo_template,
        sub { $orig->($mojo_template, @args) });
    }
  );

  return;
}

sub _in_template_span ($self, $mojo_template, $render) {
  my $name = _code_name($mojo_template);
  local $Path_by_name{$name} = $Path_of{$mojo_template}    ## no critic (Variables::ProhibitLocalVars)
    if defined $name;

  return $self->_fix_exception($mojo_template, $render->())
    if !$self->tracing || !Sentry::Scope->get_active_span;

  # Errors raised while rendering belong to the template's span
  return $self->in_active_span(
    {
      op          => 'template.render',
      description => _description($mojo_template->name),
      data        => { compiled => $mojo_template->compiled ? 'yes' : 'no' },
    },
    sub ($span) {
      my $output = $self->_fix_exception($mojo_template, $render->());

      # A failed template returns its exception instead of dying
      Sentry::Integration::Base::guarded(
        sub { $span->status('internal_error') })
        if $span && _is_exception($output);
      return $output;
    },
  );
}

# Mojo::Template returns exceptions instead of throwing them
sub _fix_exception ($self, $mojo_template, $output) {
  Sentry::Integration::Base::guarded(
    sub { _fix_template_stack_frames($mojo_template->namespace, $output) })
    if $self->fix_stacktrace && _is_exception($output);
  return $output;
}

sub _is_exception ($output) {
  return blessed $output && $output->isa('Mojo::Exception');
}

# The template name only, as for other template engines. Mojolicious names
# templates `template "x.html.ep"` (also `... from DATA section`) and
# `inline template "<md5 of the text>"`; render_file names it by its path,
# of which the directories would only show where the application lives.
sub _description ($name) {
  my $template = _template_name($name);
  return $template if defined $template;
  return _INLINE   if $name =~ /\Ainline template "/ || $name eq _DEFAULT_NAME;
  return File::Spec->file_name_is_absolute($name) ? basename($name) : $name;
}

# The name of the template in its #line directives, which cannot have quotes
sub _code_name ($mojo_template) {
  my $name = $mojo_template->name;
  return defined $name ? $name =~ tr/"//dr : undef;
}

# Of templates Mojolicious renders by name, also those of a DATA section.
# Frames name them without the quotes (see _code_name).
sub _template_name ($name) {
  my (undef, $template)
    = $name =~ /\Atemplate ("?)(.*?)\1(?: from DATA section)?\z/s;
  return $template;
}

# What the wrapper uses of templates and their exceptions
sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['Mojo::Template',  qw(namespace name compiled render_file)],
    ['Mojo::Exception', qw(frames)],
  );
}

# The namespace of template code is the same for all templates, and the one
# of Mojolicious::Plugin::EPRenderer contains a hash value, which would mess up
# issue grouping. Frames of templates Mojolicious renders by name get the
# template's name (relative to the renderer's paths) as module and file
# name instead: Sentry groups frames without module by the base name of the
# file, which would put a/index.html.ep and b/index.html.ep together. Their
# source is the file the template was read from, if any, recorded aside
# (see Sentry::Exception::_with_template_files). In caller() layout
# a frame names the subroutine called there, so the one compiled from a
# template shows up in its calling frame.
sub _fix_template_stack_frames($namespace, $exc) {
  my %files;
  for my $frame ($exc->frames->@*) {
    if ($frame->[0] && $frame->[0] eq $namespace && $frame->[1]) {
      my $name = _template_name($frame->[1]);
      $files{$name} = template_file($name, $Path_by_name{ $frame->[1] })
        if defined $name;
      $frame->@[0, 1] = defined $name ? ($name, $name) : ('', $frame->[1]);
    }

    my $subroutine = \$frame->[Sentry::Stacktrace::CALLER_SUBROUTINE];
    next              if !$$subroutine || $$subroutine !~ s/^\Q$namespace\E:://;
    $$subroutine = '' if $$subroutine eq '__ANON__';
  }
  Sentry::Stacktrace::Registry->record_template_files($exc, \%files) if %files;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MojoTemplate - Spans for Mojo::Template

=head1 DESCRIPTION

Enabled by default. Records rendering of L<Mojo::Template> templates as span
(op C<template.render>), named after the template as the renderer looks it
up (e.g. C<order.html.ep>, also for templates of a C<DATA> section), the
file name of templates rendered with C<render_file> from an absolute path,
or C<< <inline> >> for inline templates and those without a name.
Templates rendered again after they were compiled, e.g. from the cache of
L<Mojolicious::Renderer>, get spans as well. Errors raised
while rendering are captured with the template's span.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 fix_stacktrace

Names the frames of template exceptions after the template instead of the
generated sandbox namespace, which contains a random value. Templates the
renderer renders by name (e.g. C<a/index.html.ep>, relative to its
C<paths>, also those of a C<DATA> section) are module and file name of
their frames: Sentry groups frames without module by the
base name of their file only, which would put the errors of
C<a/index.html.ep> and C<b/index.html.ep> into one issue. Their source
context (see L<Sentry::SDK/"include_source_context">) is that of the file
the template was read from, none for templates of a C<DATA> section.
Default: 1.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.template.mojo_template> (see
L<Sentry::Integration::Base/"origin">).

=back

=cut
