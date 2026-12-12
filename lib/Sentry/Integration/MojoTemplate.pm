package Sentry::Integration::MojoTemplate;
use Sentry::Internal::Base 'Sentry::Internal::Integration::Template';

use Sentry::Instrumentation::Local qw(local_value);
use Sentry::Internal::SpanStatus   ();

use File::Basename        qw(basename);
use File::Spec            ();
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util          qw(blessed refaddr);
## no perlimports
use Sentry::Integration::DieHandler ();    # called by the templates' code
## use perlimports
use Sentry::Internal::CallContext ();
use Sentry::Internal::Guard       ();
use Sentry::Internal::Integration::TemplateFrames
  qw(INLINE_TEMPLATE RENDER_OP rendered_template_file template_file);
use Sentry::Internal::Stacktrace ();
use Sentry::Internal::Process    ();

sub origin ($self) {'auto.template.mojo_template'}

has fix_stacktrace => (default => 1);

# Of templates not named by the application
use constant _DEFAULT_NAME => 'template';

# Set while Mojo::Template->render records a template: the process call it
# makes on that template must not get a second span
our $Rendering;    ## no critic (Variables::ProhibitPackageVars)

# Set while Mojo::Template->render_file renders a template: the file it
# read is that template's
our $Reading;      ## no critic (Variables::ProhibitPackageVars)

# The file a template was read from by render_file, kept for the renders of
# the compiled template (the renderer caches it), not for text the same
# object renders later
fieldhash my %Path_of;

# The templates rendered: the namespace of their code => { name in their
# code (see _code_name) => the file read, undef if none }, of templates
# Mojolicious names (not inline ones, named after their text). Kept: frames
# name them also after rendering (an exception captured later), and there
# are no more than the application has templates and renderers.
my %Templates;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__, sub { %Templates = () });

# Mojo::Template puts a die handler of its own in effect right before the
# code of a template runs, which hides the SDK's: an exception object it
# lets through would only be seen as the renderer rethrows it, without the
# place it was thrown. The template's code puts the SDK's in front again.
# Without a newline: Mojo::Template puts it on the line of the template's
# first one, whose lines stay as they are. Whether the SDK's handler is in
# effect, and enabled, is told while the template runs (see
# Sentry::Integration::DieHandler), not by fix_stacktrace: that is about
# names only.
use constant _DIE_HANDLER_IN_FRONT => 'local $SIG{__DIE__} = '
  . 'Sentry::Integration::DieHandler->handler_in_front;';

# Mojo::Template's (SandBox) and those of Mojolicious::Plugin::EPRenderer,
# which contain a hash value: only template code
use constant _GENERATED_NAMESPACE =>
  qr/\AMojo::Template::Sand(?:box|Box)(?:::|\z)/;

sub install ($self) {

  # What the renderer renders template files with. Read here, not by the SDK:
  # no other file is taken for a template's source.
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'render_file',
    {
      before => sub ($integration, $context, $mojo_template, $path, @) {
        $Path_of{$mojo_template} = File::Spec->rel2abs($path);
        return local_value(\$Reading, $mojo_template);
      },
    }
  );

  # Its span also covers parsing. It returns the output, or the exception of
  # a failed template instead of dying: a scalar in any context.
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'render',
    {
      before => sub ($integration, $context, $mojo_template, @) {
        delete $Path_of{$mojo_template}
          if !$Reading || refaddr $Reading != refaddr $mojo_template;
        return {
          template  => $mojo_template,
          reading   => local_value(\$Reading,   undef),
          rendering => local_value(\$Rendering, $mojo_template),
          rendered  => $integration->_start_render($context, $mojo_template),
        };
      },
      after          => \&_render_done,
      finally        => \&_end_render,
      scalar_in_void => 1,
    }
  );

  # What renders templates compiled before, e.g. those the renderer cached
  $self->patch(
    'Mojo::Template',
    'Mojo::Template',
    'process',
    {
      before => sub ($integration, $context, $mojo_template, @) {
        my $recorded = $Rendering && $Rendering == $mojo_template;
        return {
          template      => $mojo_template,
          rendering     => local_value(\$Rendering, undef),
          handler_first => _with_die_handler($mojo_template),
          $recorded
          ? ()
          : (rendered => $integration->_start_render($context, $mojo_template)
          ),
        };
      },
      after          => \&_render_done,
      finally        => \&_end_render,
      scalar_in_void => 1,
    }
  );

  # Frames are named when stack traces are built: those of exceptions, and
  # live stacks taken while template code runs (attach_stacktrace, the
  # query source of a database span)
  # The integration of the current client tells, as for the patches
  Sentry::Internal::Stacktrace->set_frame_rewriter(
    __PACKAGE__,
    sub () {
      return undef if !%Templates;
      my $integration
        = Sentry::Internal::CallContext->current->integration(__PACKAGE__);
      return undef if !$integration || !$integration->fix_stacktrace;
      return sub ($frames) {
        [map { rewritten_frame(\%Templates, $_) } $frames->@*];
      };
    }
  );

  return;
}

# Errors raised while rendering belong to the template's span
sub _start_render ($self, $context, $mojo_template) {
  _remember($mojo_template);
  return $self->start_template(
    $self->instrumentation($context),
    sub {
      +{
        op          => RENDER_OP,
        description => _description($mojo_template->name),
        data        => { compiled => $mojo_template->compiled ? 'yes' : 'no' },
      };
    }
  );
}

sub _render_done ($self, $context, $state, $outcome) {
  my $rendered = $state->{rendered} or return;
  if ($outcome->has_returned) {
    my $output = $outcome->value;
    $self->_fix_exception($state->{template}, $output);

    # A failed template returns its exception instead of dying
    $rendered->{span}->set_status(Sentry::Internal::SpanStatus::ERROR)
      if $rendered->{span} && _is_exception($output);
  }
  $self->template_done($context, $rendered, $outcome);
  return;
}

sub _end_render ($self, $context, $state, $outcome) {
  $self->end_template($context, $state->{rendered}, $outcome)
    if $state->{rendered};
  return;
}

# Compiles the template with the SDK's die handler in front of
# Mojo::Template's (see _DIE_HANDLER_IN_FRONT): what puts its prepend back
# as it was, once the call is over
sub _with_die_handler ($mojo_template) {
  return undef if $mojo_template->compiled;

  my $prepend = $mojo_template->prepend;
  my $restore
    = Sentry::Internal::Guard->new(
      sub ($, $, $template, $original) { $template->prepend($original) },
      $mojo_template, $prepend);
  $mojo_template->prepend(_DIE_HANDLER_IN_FRONT . $prepend);
  return $restore;
}

sub _remember ($mojo_template) {
  my $names = $Templates{ $mojo_template->namespace } //= {};
  my $name  = _code_name($mojo_template);
  $names->{$name} = $Path_of{$mojo_template}
    if defined $name && defined _template_name($name);
  return;
}

# Mojo::Template returns exceptions instead of throwing them. One of
# compiling a template has the stack of the code calling it, without the
# template.
sub _fix_exception ($self, $mojo_template, $output) {
  _add_compile_error_frame($mojo_template, $output)
    if $self->fix_stacktrace
    && _is_exception($output)
    && !$mojo_template->compiled;
  return;
}

# The frame of the template at the line perl names, as if its code ran
# there; the frame outside of it then calls no subroutine. Named like the
# other frames of the template (see rewritten_frame).
sub _add_compile_error_frame ($mojo_template, $exception) {
  my $code_name = _code_name($mojo_template) // return;
  my ($line) = ($exception->message // '') =~ / at \Q$code_name\E line (\d+)/
    or return;
  my $frames = $exception->frames;
  return if $frames->@* && ($frames->[0][1] // '') eq $code_name;

  $frames->[0][Sentry::Internal::Stacktrace::CALLER_SUBROUTINE] = ''
    if $frames->@*;
  unshift $frames->@*, [$mojo_template->namespace, $code_name, $line, ''];
  return;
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
  return INLINE_TEMPLATE
    if $name =~ /\Ainline template "/ || $name eq _DEFAULT_NAME;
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
# source is the file the template was read from, if any. In caller() layout
# a frame names the subroutine called there, so the one compiled from a
# template shows up in its calling frame. The frame itself stays as it is
# (it may be the application's, e.g. of a Mojo::Exception), a copy differs.
sub rewritten_frame ($templates, $frame) {
  my ($package, $file, undef, $subroutine) = $frame->@*;
  my $names = defined $package ? $templates->{$package} : undef;
  my $in_template
    = $names
    && defined $file
    && (exists $names->{$file} || $package =~ _GENERATED_NAMESPACE);

  # A namespace of the application has other code, too
  my ($namespace, $called) = ($subroutine // '') =~ /\A(.+)::([^:]*)\z/s;
  my $calls_template
    = defined $namespace
    && exists $templates->{$namespace}
    && $namespace =~ _GENERATED_NAMESPACE;
  return $frame if !$in_template && !$calls_template;

  my @rewritten = $frame->@*;
  if ($in_template) {
    my $name = _template_name($file);
    @rewritten[0, 1] = defined $name
      ? (
        $name,
        defined $names->{$file}
        ? rendered_template_file($name, $names->{$file})
        : template_file($name)
      )
      : ('', $file);
  }
  $rewritten[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE]
    = $called eq '__ANON__' ? '' : $called
    if $calls_template;
  return \@rewritten;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
L<Mojolicious::Renderer>, get spans as well; the attribute C<compiled>
(C<yes> or C<no>) tells them apart. A template that fails gets status
C<error>. Errors raised
while rendering are captured with the template's span.

Exception objects thrown in code a template calls (e.g. a helper's
C<die> with an object) get the stack trace of their throw, with the
template's frame (see L<Sentry::Integration::DieHandler>): the templates
compiled from L<Sentry::SDK/"init"> on put the SDK's die handler in front
of the one Mojo::Template puts in effect for their code, which would hide
it. Templates compiled before keep the stack of the renderer rethrowing
them.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 fix_stacktrace

Names the frames of template code after the template instead of the
generated sandbox namespace, which contains a random value: those of
exceptions, and those of stack traces taken while a template runs (e.g.
with L<Sentry::SDK/"attach_stacktrace"> or the query source of a database
span). Templates the
renderer renders by name (e.g. C<a/index.html.ep>, relative to its
C<paths>, also those of a C<DATA> section) are module and file name of
their frames: Sentry groups frames without module by the
base name of their file only, which would put the errors of
C<a/index.html.ep> and C<b/index.html.ep> into one issue. Their source
context (see L<Sentry::SDK/"include_source_context">) is that of the file
the template was read from, none for templates of a C<DATA> section or
rendered from text, and they are application code unless that file is in
a library directory (see L<Sentry::SDK/"in_app_include, in_app_exclude">). A template that fails to
compile gets a frame at the line perl names, as if its code ran there; the
frame calling it then names no subroutine, also in the frames of the
L<Mojo::Exception>. The frames of a Mojo::Exception are left as they are
otherwise; the names are those of the stack trace sent. Default: 1.

=head1 FOR TESTS

For the SDK's own tests; not for applications.

=head2 rewritten_frame

  my $frame = Sentry::Integration::MojoTemplate::rewritten_frame(
    \%templates, $caller_frame);

The frame (in C<caller> layout) as the stack trace names it, given the
templates rendered (the namespace of their code => { name in their code
=> the file read }): the frame itself if it is not a template's.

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
