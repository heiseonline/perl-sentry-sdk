package Sentry::Integration::TemplateToolkit;
use Sentry::Internal::Base 'Sentry::Internal::Integration::Template';

use Sentry::Instrumentation::Local qw(local_value);
use Sentry::Internal::SpanStatus ();

use Hash::Util qw(lock_hashref_recurse);
use List::Util qw(uniq);
use Hash::Util::FieldHash qw(fieldhash);
use Scalar::Util qw(blessed);
use File::Spec ();
use Sentry::Internal::Integration::TemplateFrames qw(
  current_frames INLINE_TEMPLATE name_below RENDER_OP rendered_template_file
  restore_throw_in_template template_file
);
use Sentry::Internal::CallContext ();
use Sentry::Internal::Exception ();
use Sentry::Internal::Stacktrace ();
use Sentry::Internal::Stacktrace::LocalVariables ();
use Sentry::Internal::Stacktrace::Registry ();
use Sub::Util qw(set_subname subname);
use Sentry::Internal::Process ();

sub origin($self) {
  'auto.template.template_toolkit';
}

has included_templates => (default => true);
has fix_stacktrace => (default => true);

# BLOCKs are anonymous subroutines: named, stack traces can tell them apart
use constant _BLOCK_PREFIX => 'Template::Document::BLOCK ';

# Exceptions that end rendering on purpose
use constant _FLOW_CONTROL => lock_hashref_recurse({
  stop => true,
  return => true,
});

# Template Toolkit has one class for all its exceptions; their type (file
# for templates missing or failing to compile, undef, plugin or one a
# template throws) tells what failed
Sentry::Internal::Exception->register_adapter(
  'Template::Exception',
  type => sub ($exception) {
    my $object = $exception->reported;
    my $type = $object->type;
    return defined $type && !ref $type && $type =~ /\A[\w.:-]{1,64}\z/
      ? ref($object) . "[$type]"
      : undef;
  },
);

# Without FILE_INFO, a compiled template's code is named "(eval N)" in
# Template::Document: still the application's template
Sentry::Internal::Stacktrace->register_template_package('Template::Document');

# The packages compiled templates run in, see _template_files
use constant _TEMPLATE_PACKAGES => lock_hashref_recurse({
  'Template::Document' => true,
  'Template::Provider' => true,
});

# The output a template has rendered so far may be big and hold any data
# of the page
Sentry::Internal::Stacktrace::LocalVariables->hide_variables($_, '$output')
  for keys _TEMPLATE_PACKAGES->%*;

# Where Template Toolkit created its exceptions: [frames, variables]
fieldhash my %Throw_of;

# The directories of INCLUDE_PATH templates were rendered from, the latest
# last, to name templates on the stack (see _template_file). Bounded for
# INCLUDE_PATHs computed per request.
my @Include_dirs;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__,
  sub { @Include_dirs = () },
);
use constant _MAX_INCLUDE_DIRS => 64;

# Set while Template::Service->process records a template: the context then
# renders it as compiled document, which must not get a second span.
# Dynamically scoped, and reset for everything the context renders, so that
# it holds for that one call only.
our $Service_records_document; ## no critic (Variables::ProhibitPackageVars)

# Context classes => whether they find BLOCKs as Template::Context does,
# see _all_defined_blocks
my %Looks_up_blocks;

sub install($self) {
  # What Template->process renders with. Its span also covers loading and
  # compiling the template, which fail before the context renders anything.
  # It returns the output, or undef and sets error instead of dying: a
  # scalar in any context.
  $self->patch('Template::Service', 'Template::Service', 'process', {
    before => \&_start_service,
    after => \&_service_done,
    finally => \&_end_render,
    scalar_in_void => true,
  });

  # Every error of Template Toolkit becomes a Template::Exception, which it
  # throws again at each level up to Template::Service: the stack of the
  # place the error came from, with the templates on it, is only seen here
  $self->patch('Template::Exception', 'Template::Exception', 'new', {
    before => \&_exception_info,
    after => \&_exception_made,
  });

  $self->patch('Template::Document', 'Template::Document', 'new', {
    before => \&_fixing_stacktrace,
    after => \&_document_made,
  });

  # INCLUDE, PROCESS and WRAPPER, and the PRE_PROCESS, POST_PROCESS and
  # WRAPPER templates of the configuration. BLOCKs, which pages include by
  # the thousand, are rendered by the original alone.
  $self->patch(
    'Template::Context',
    'Template::Context',
    'process',
    {
      before => \&_start_include,
      arguments => \&_resolved_arguments,
      after => \&_include_done,
      finally => \&_end_render,
    },
    records => \&_wraps_include,
  );

  Sentry::Internal::Stacktrace->set_frame_rewriter(
    __PACKAGE__,
    \&_frame_rewriter,
  );
  return;
}

sub _start_service($self, $context, $service, $template, @) {
  my $records = local_value(\$Service_records_document, true);
  _remember_include_dirs($service->context) if $self->fix_stacktrace;
  return {
    service => $service,
    records => $records,
    template => $self->_start_render(
      $self->instrumentation($context),
      _description($template),
    ),
  };
}

# Failed first: a failed span is kept, also if quick
sub _service_done($self, $context, $state, $outcome) {
  if ($outcome->has_returned && !defined $outcome->value) {
    my $span = $state->{template} && $state->{template}{span};
    my $service = $state->{service};
    $span->set_status(Sentry::Internal::SpanStatus::ERROR) if $span;
    _restore_throw($service->context, $service->error) if $self->fix_stacktrace;
  }
  $self->_render_done($context, $state->{template}, $outcome);
  return;
}

sub _exception_info($self, $context, $class, $type = undef, $info = undef, @) {
  return if !$self->fix_stacktrace || exists _FLOW_CONTROL->{$type // ''};
  return \$info;
}

sub _exception_made($self, $context, $info, $outcome) {
  _remember_throw($outcome->value, $$info) if $outcome->has_returned;
  return;
}

sub _fixing_stacktrace($self, $context, @) {
  return $self->fix_stacktrace ? true : ();
}

sub _document_made($self, $context, $, $outcome) {
  my $document = $outcome->value;
  _name_blocks($document) if $outcome->has_returned && blessed $document;
  return;
}

sub _start_include($self, $context, $tt_context, $templates, @) {
  my $recorded =
    $Service_records_document && ref $templates && ref $templates ne 'ARRAY';

  # Without Template::Service recording, BLOCKs alone never get here
  my $includes =
    !$recorded &&
    $self->included_templates &&
    !($Service_records_document &&
      _all_defined_blocks($tt_context, $templates));

  # Nothing to do: the original runs alone, as for the BLOCKs pages
  # include by the thousand
  return if !$includes && !$Service_records_document;
  my $state = { records => local_value(\$Service_records_document, false) };
  return $state if !$includes;
  my $instrumentation = $self->instrumentation($context);
  my $parent = $instrumentation->parent_span or return $state;

  # Resolved also in a trace not recorded: a file counts as a discarded
  # span there, a BLOCK does not. The original renders what was resolved,
  # so a file is not looked up twice.
  my ($files, $resolved) = _resolve($tt_context, $templates);
  return $state if $files && !$files->@*;

  # A template that cannot be loaded fails again in the original, in its
  # span
  $state->{resolved} = $resolved;
  return $state if !$instrumentation->records_in($parent);
  $state->{template} = $self->start_template($instrumentation, {
    op => RENDER_OP,
    description => $files ? _description($files) : _description($templates),
  });
  return $state;
}

sub _resolved_arguments(
  $self,
  $context,
  $state,
  $tt_context,
  $templates,
  @args,
) {
  return ($tt_context, $state->{resolved} // $templates, @args);
}

sub _include_done($self, $context, $state, $outcome) {
  $self->_render_done($context, $state->{template}, $outcome);
  return;
}

# Frames are named when stack traces are built: those of every exception
# thrown with templates on the stack, and live stacks taken while templates
# run. The integration of the current client tells.
sub _frame_rewriter() {
  return undef if !$INC{'Template/Document.pm'};
  my $integration = Sentry::Internal::CallContext->current->integration(
    __PACKAGE__,
  );
  return undef if !$integration || !$integration->fix_stacktrace;
  return \&_template_frames;
}

# The state of a template rendered in its span, so that spans and errors of
# the code it calls (nested templates, plugins, database queries) belong to
# it. None outside of a span.
sub _start_render($self, $instrumentation, $description) {
  return undef if !$instrumentation->recording_parent;
  return $self->start_template($instrumentation, {
    op => RENDER_OP,
    description => $description,
  });
}

sub _render_done($self, $context, $template, $outcome) {
  return if !$template;

  # [% STOP %] ends rendering by an exception, successfully
  $template->{span}->set_status(Sentry::Internal::SpanStatus::OK)
    if $template->{span} && _is_stop($outcome->error);
  $self->template_done($context, $template, $outcome);
  return;
}

sub _end_render($self, $context, $state, $outcome) {
  $self->end_template($context, $state->{template}, $outcome)
    if $state->{template};
  return;
}

# Compiles $templates as Template::Context->process would, and returns the
# compiled template files (BLOCKs get no span, like partials elsewhere) and
# what to render instead of $templates, so that they are not loaded twice.
# BLOCKs stay as they were given: passed compiled, a BLOCK would lose its
# name, which `component.name` shows. Returns nothing if a template cannot be loaded.
# Called by the before phase, whose eval already keeps $SIG{__DIE__} away
# from the error, which the original raises again.
sub _resolve($context, $templates) {
  my $list = ref $templates eq 'ARRAY';
  my @given = $list ? $templates->@* : $templates;
  my @compiled;
  {
    local $@; ## no critic (Variables::RequireInitializationForLocalVars)
    eval {
      @compiled = map { $context->template($_) } @given;
      1;
    } or return;
  }
  return if !@compiled;

  my (@files, @resolved);
  for my $i (keys @given) {
    my $is_block = _is_block($given[$i], $compiled[$i]);
    push @files, $compiled[$i] if !$is_block;
    push @resolved, $is_block ? $given[$i] : $compiled[$i];
  }

  return (\@files, $list ? \@resolved : $resolved[0]);
}

# Whether the wrapper of Template::Context->process runs (see records of
# Sentry::Instrumentation::Patcher's around): not for BLOCKs alone, unless
# Template::Service records the document. No signature: arguments of any
# number are the original's to reject.
sub _wraps_include(@args) {
  my ($context, $templates) = @args;
  return (
    $Service_records_document ||
    !_all_defined_blocks($context, $templates)
  );
}

# Whether $templates are all BLOCKs that Template::Context's template()
# finds before it asks the providers: those of the BLOCKS configuration and
# the templates processed so far, and those of the documents rendering. A
# context class looking them up otherwise is asked by _resolve, and so are
# BLOCKs only the providers find (EXPOSE_BLOCKS' "file/block").
sub _all_defined_blocks($context, $templates) {
  return false if !blessed $context;
  my $looks_up_blocks =
    $Looks_up_blocks{ref $context} //= do {
      my $template = $context->can('template');
      defined $template && $template == \&Template::Context::template;
    };
  return false if !$looks_up_blocks;
  for my $name (ref $templates eq 'ARRAY' ? $templates->@* : $templates) {
    my $block = ref $name ? $name : _defined_block($context, $name);
    return false if !$block || !_is_block($name, $block);
  }
  return true;
}

sub _defined_block($context, $name) {
  return undef if !defined $name;
  my $block = ($context->{BLOCKS} // {})->{$name};
  return $block if $block;
  for my $blocks (($context->{BLKSTACK} // [])->@*) {
    $block = $blocks && $blocks->{$name};
    return $block if $block;
  }
  return undef;
}

# BLOCKs are code; those of the BLOCKS configuration given as text compile
# to documents without a name
sub _is_block($given, $compiled) {
  return (
    ref $compiled eq 'CODE' ||
    (!ref $given && _description($compiled) eq INLINE_TEMPLATE)
  );
}

sub _is_stop($error) {
  return blessed $error &&
    $error->isa('Template::Exception') &&
    $error->type eq 'stop';
}

sub _name_blocks($document) {
  my $blocks = $document->{_DEFBLOCKS};
  for my $name (keys(($blocks // {})->%*)) {
    my $code = $blocks->{$name};
    set_subname(_BLOCK_PREFIX . $name, $code)
      if ref $code eq 'CODE' && subname($code) =~ /::__ANON__\z/;
  }
  return;
}

# A message thrown in code the template called (e.g. a plugin's die) has
# the stack of its throw, as the die handler recorded it. Exceptions
# Template Toolkit raises itself (THROW, a missing template, a parse error)
# are created where they are raised.
sub _remember_throw($exception, $info) {
  my $frames =
    defined $info && Sentry::Internal::Stacktrace::Registry->frames_for($info);
  $Throw_of{$exception} = $frames
    ? [$frames, Sentry::Internal::Stacktrace::Registry->variables_for($info)]
    : [current_frames()];
  return;
}

# Template::Service has handed the exception to the application, which
# rethrows it from there, or captures or logs it
sub _restore_throw($context, $exception) {
  return if !blessed $exception || !$exception->isa('Template::Exception');
  my $throw = $Throw_of{$exception} or return;
  my ($frames, $variables) = $throw->@*;

  # A parse error happens before any code of the template runs. Its info
  # is the exception of Template::Provider, made a file error.
  my ($name, $line) =
    ($exception->type // '') eq 'file'
      ? ($exception->info // '') =~ /\Aparse error - (.+?) line (\d+): /s
      : ();
  return defined $name
    ? restore_throw_in_template(
      $exception,
      $frames,
      $variables,
      _parsed_file($context, $name),
      $line,
    )
    : Sentry::Internal::Stacktrace::Registry->restore_throw(
      $exception,
      $frames,
      $variables,
    );
}

# A parse error names the template only: its file is the first one of that
# name in INCLUDE_PATH, as Template::Provider looks it up
sub _parsed_file($context, $name) {
  return template_file(INLINE_TEMPLATE) if _is_text($name);
  return template_file($name, $name)
    if File::Spec->file_name_is_absolute($name);

  # RELATIVE: relative to the working directory, which may have changed
  return template_file($name) if $name =~ m{\A\.\.?/};
  my ($path) = grep { -f }
    map { File::Spec->catfile($_, $name) }
    _include_paths($context);
  return template_file($name, $path);
}

sub _remember_include_dirs($context) {
  my @new = uniq _include_paths($context);
  my %new = map { ($_ => true) } @new;
  @Include_dirs = ((grep { !$new{$_} } @Include_dirs), @new);
  splice @Include_dirs, 0, @Include_dirs - _MAX_INCLUDE_DIRS
    if @Include_dirs > _MAX_INCLUDE_DIRS;
  return;
}

# Compiled templates run with #line directives naming their file: their
# frames are made to name the template as Template Toolkit does (relative
# to INCLUDE_PATH), also as their module, whatever package their code was
# compiled in (Template::Document, Template::Provider for COMPILE_DIR):
# Sentry groups frames without one by the base name of the file only,
# which would put account/index.tt and shop/index.tt together. The file
# stays the source of the frame. The function of a frame is the BLOCK it is
# in, none for the template's body.
sub _template_frames($frames) {
  my %file_of = map { ($_ => _template_file($_)) } _template_files($frames);
  return $frames if !%file_of;

  my @frames = map { [$_->@*] } $frames->@*;

  my %containing;
  for my $i (keys @frames) {
    my $frame = $frames[$i];
    next if !defined $frame->[1] || !exists $file_of{$frame->[1]};
    my $file = $file_of{$frame->[1]};
    $frame->@[0, 1] = ($file->name, $file);

    # In caller() layout, the next outer frame names the code containing
    # this place: the template's body or a BLOCK
    my ($outer) = grep { !_is_eval_block($frames[$_]) } $i + 1 .. $#frames;
    $containing{$outer} = 1 if defined $outer;
  }
  for my $frame (@frames[keys %containing]) {
    my $subroutine = \$frame->[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE];
    $$subroutine =
      ($$subroutine // '') =~ /\A\Q${\_BLOCK_PREFIX}\E(.*)\z/s ? $1 : '';
  }

  return \@frames;
}

# The files of compiled templates on the stack, told by how Template
# Toolkit calls them: Template::Document runs a template's body, the
# context its BLOCKs (named by _name_blocks). Template code runs in the
# package it was compiled in, Template::Document, or Template::Provider when
# loaded from COMPILE_DIR, which also catches MACROs, wherever they are
# called from. Never an application's module that happens to lie below
# INCLUDE_PATH.
sub _template_files($frames) {
  my $document = $INC{'Template/Document.pm'} // '';
  my $context = $INC{'Template/Context.pm'} // '';
  my $provider = $INC{'Template/Provider.pm'} // '';
  my %files;
  for my $i (keys $frames->@*) {
    my ($package, $file, undef, $subroutine) = $frames->[$i]->@*;

    # Frames of templates named before are no files
    next if !defined $file || ref $file;
    $files{$file} = 1
      if exists _TEMPLATE_PACKAGES->{$package // ''} &&
        $file ne $document &&
        $file ne $provider;

    my $inner = $i > 0 && $frames->[$i - 1][1];
    $files{$inner} = 1
      if defined $inner &&
        !ref $inner &&
        ($file eq $document ||
          ($file eq $context &&
            ($subroutine // '') =~ /\A\Q${\_BLOCK_PREFIX}/));
  }
  delete @files{$document, $context};

  # Without FILE_INFO, templates have no #line directives: their code is
  # named after a counter of string evals, which differs in every process
  return grep { !/\A\(eval \d+\)/ } keys %files;
}

sub _is_eval_block($frame) {
  return (
    ($frame->[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE] // '') eq
      '(eval)' &&
    !defined $frame->[Sentry::Internal::Stacktrace::CALLER_EVALTEXT]
  );
}

# Templates compiled from text are named after the kind of text and have no
# file; those loaded from an absolute path (ABSOLUTE) keep it as name. A
# file below several directories of INCLUDE_PATHs (e.g. tpl/ and tpl/mail/)
# is named after the outermost: always the same, whichever rendered last,
# and tpl/mail/x.tt stays apart from tpl/x.tt.
sub _template_file($file) {
  return template_file(INLINE_TEMPLATE) if _is_text($file);
  my ($name) = sort { length $b <=> length $a || $a cmp $b }
    grep { defined }
    map { name_below($file, $_) }
    @Include_dirs;

  # Compiled from that file: only Template Toolkit writes #line directives
  # naming files below INCLUDE_PATH, unless a template's Perl code does
  return rendered_template_file($name, $file) if defined $name;

  # Not read from INCLUDE_PATH: a provider's own name, unless absolute
  return template_file(
    $file,
    File::Spec->file_name_is_absolute($file) ? $file : undef,
  );
}

# Template::Provider names templates from text after the kind of text
sub _is_text($name) {
  return $name =~ /\Ainput (?:text|file handle)\z/;
}

sub _include_paths($context) {
  return map { ($_->paths // [])->@* }
    grep { blessed $_ && $_->can('paths') }
    ($context->load_templates // [])->@*;
}

# Names of templates, never their content. Compiled templates keep the name
# they were loaded by; text and file handles have none.
sub _description($templates) {
  return join ', ', map { _description($_) } $templates->@*
    if ref $templates eq 'ARRAY';
  return $templates if defined $templates && !ref $templates;

  return INLINE_TEMPLATE
    if !blessed $templates || !$templates->isa('Template::Document');

  my $name = $templates->name;
  return defined $name && $name !~ /\Ainput (?:text|file handle)\z/
    ? $name
    : INLINE_TEMPLATE;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
rendering a block for each of 1000 rows does not make 1000 spans. A loop
including a template file for each row still does, unless the included
templates are quicker than L<Sentry::SDK/"template_span_min_duration_ms">
and have no spans of their own; disable L</"included_templates"> for such
pages. Loading and compiling an included
file counts towards the
template including it: whether a name is a file is known only once it is
loaded. This covers L<CGI::Application::Plugin::TT> and other code
rendering through L<Template> or L<Template::Service>.

A template that fails gets status C<error>, also if a C<TRY>
around it catches the error. C<[% STOP %]> is no failure. Return values and
errors of Template Toolkit are unchanged.

=head2 Stack traces

Template Toolkit catches every error of a template, wraps it in a
L<Template::Exception> and returns that from C<< Template->process >>, so
the application dies with it far from where it happened, typically in one
render helper (e.g. L<CGI::Application::Plugin::TT>'s C<tt_process>) for
all templates. Sentry groups errors by the in-app frames of their stack
trace, which would then be the same for the errors of all templates.

With L</"fix_stacktrace">, the exception gets the stack trace of the place
the error came from: the code a template called (e.g. a plugin's C<die>),
with a frame for each template and line on the way, or for a C<THROW>,
a missing template or a parse error, the place in the template. Template
frames name the template as Template Toolkit does (relative to
C<INCLUDE_PATH>; templates from text C<< <inline> >>) as module and file
name, and the C<BLOCK> they are in as function, none for a template's
body; they are application code unless the template's file is in a
library directory (see L<Sentry::SDK/"in_app_include, in_app_exclude">). Their source context (see
L<Sentry::SDK/"include_source_context">) is that of the template's file,
none for templates from text. The module is what Sentry groups them by: by
file name, it would only take the base name, the same for
C<account/index.tt> and C<shop/index.tt>. So the errors of different
templates, included templates and C<BLOCK>s make issues of their own.

Template frames are named so in the stack traces of all exceptions (also
those the application captures in code a template calls) and of stacks
taken while a template runs (e.g. with L<Sentry::SDK/"attach_stacktrace">),
whether the template was compiled anew or loaded from C<COMPILE_DIR>. A
file below several directories of the C<INCLUDE_PATH>s rendered from is
named after the outermost. Directories are those of the last 64 rendered
from: an C<INCLUDE_PATH> computed per request with more of them names a
template after its file if that is not among them.

Where local variables are taken (see L<Sentry::SDK/"include_local_variables">),
template frames carry those of the template's compiled code but
C<$output>, the output rendered so far: it may be big and hold any data
of the page.

Templates are found on the stack by the C<#line> directives of compiled
templates (also those in C<COMPILE_DIR>), which the option C<FILE_INFO>
(default on) turns on: without them, the frames of templates are left as
they are and do not tell templates apart. A parse error names its line
itself. The place of an error in code a template called is known from
L<Sentry::Integration::DieHandler> (enabled by default); without it, the
stack trace starts where Template Toolkit caught the error.

The stack trace is that of the exception object Template Toolkit returns:
the application dying with it (C<die $template-E<gt>error>, also with
C<croak>), capturing or logging it keeps it; text made of it (C<die
"Rendering failed: " . $template-E<gt>error>) or an exception of its own
wrapping it does not.

To tell them apart in stack traces, Template Toolkit's C<BLOCK>s, which
are anonymous subroutines, are named C<Template::Document::BLOCK name>
when compiled: L<Carp> and other code looking at C<caller> sees that name,
too. Templates compiled before L<Sentry::SDK/"init"> (e.g. cached by a
preforking server's parent) keep anonymous C<BLOCK>s, whose frames name no
function: initialize the SDK before rendering.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 fix_stacktrace

Gives L<Template::Exception>s the stack trace of the place the error came
from, and names the frames of templates in all stack traces, see
L</"Stack traces">. Default: 1.

=head2 included_templates

Record the template files a template renders as child spans. Default: 1.
With 0, only the templates rendered by C<< Template->process >> get spans:

  use Sentry::Integration::TemplateToolkit;

  Sentry::SDK->init({
    integrations => [
      Sentry::Integration::TemplateToolkit->new(included_templates => 0),
    ],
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
