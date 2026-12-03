package Sentry::Integration::MojoTemplate;
use Sentry::Base 'Sentry::Integration::Base';

use File::Basename     qw(basename);
use File::Spec         ();
use Scalar::Util       qw(blessed);
use Sentry::Scope      ();
use Sentry::Stacktrace ();

sub origin ($self) {'auto.template.mojo_template'}

has fix_stacktrace => 1;

use constant _INLINE => '<inline>';

# Of templates not named by the application
use constant _DEFAULT_NAME => 'template';

# Set while Mojo::Template->render records a template: the process call it
# makes on that template must not get a second span
our $Rendering;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {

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
  return $self->_fix_exception($mojo_template, $render->())
    if !$self->tracing || !Sentry::Scope->get_active_span;

  # Errors raised while rendering belong to the template's span
  return Sentry::Scope->with_scope(sub ($scope) {
    return $self->in_span(
      {
        op          => 'template.render',
        description => _description($mojo_template->name),
        data        => { compiled => $mojo_template->compiled ? 'yes' : 'no' },
      },
      sub ($span) {
        $scope->set_span($span) if $span;
        my $output = $self->_fix_exception($mojo_template, $render->());

        # A failed template returns its exception instead of dying
        Sentry::Integration::Base::guarded(
          sub { $span->status('internal_error') })
          if $span && _is_exception($output);
        return $output;
      },
    );
  });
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

# Of templates Mojolicious renders by name, also those of a DATA section.
# Frames name them without the quotes (#line directives cannot have them).
sub _template_name ($name) {
  my (undef, $template)
    = $name =~ /\Atemplate ("?)(.*?)\1(?: from DATA section)?\z/s;
  return $template;
}

# What the wrapper uses of templates and their exceptions
sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['Mojo::Template',  qw(namespace name compiled)],
    ['Mojo::Exception', qw(frames)],
  );
}

# The namespace of template code is the same for all templates, and the one
# of Mojolicious::Plugin::EPRenderer contains a hash value, which would mess up
# issue grouping. Without module and function, Sentry falls back to the
# template's file, named like the template (`x.html.ep`, relative to the
# templates directory) instead of `template "x.html.ep"`. In caller() layout
# a frame names the subroutine called there, so the one compiled from a
# template shows up in its calling frame.
sub _fix_template_stack_frames($namespace, $exc) {
  for my $frame ($exc->frames->@*) {
    if ($frame->[0] && $frame->[0] eq $namespace && $frame->[1]) {
      $frame->[0] = '';
      $frame->[1] = _template_name($frame->[1]) // $frame->[1];
    }

    my $subroutine = \$frame->[Sentry::Stacktrace::CALLER_SUBROUTINE];
    next              if !$$subroutine || $$subroutine !~ s/^\Q$namespace\E:://;
    $$subroutine = '' if $$subroutine eq '__ANON__';
  }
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

Removes the generated sandbox namespace from frames of template exceptions,
so that issues are grouped by template file and not by the random namespace.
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
