package Sentry::Integration::HTMLTemplate;
use Sentry::Internal::Base 'Sentry::Internal::Integration::Template';

use Sentry::Instrumentation        qw(guarded);
use Sentry::Instrumentation::Local qw(local_value);

use Scalar::Util                                  qw(reftype);
use Sentry::Internal::Integration::TemplateFrames qw(
  current_frames
  INLINE_TEMPLATE
  name_below
  RENDER_OP
  restore_throw_in_template
  template_file
);
use Sentry::Internal::Stacktrace::Registry ();
use Sentry::Internal::Try                  qw(try_catch);

# Its wrappers sit between the application and HTML::Template: croak
# reports the application's line, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub origin ($self) {'auto.template.html_template'}

# Of templates from text, in HTML::Template's errors
use constant _FAKE_PATH => '/fake/path/for/non/file/template';

has fix_stacktrace => (default => 1);

# Set while HTML::Template renders a TMPL_LOOP: it renders each row with
# output() of a template of its own, which must not get a span per row.
# Reset for what a row renders, e.g. code called for its parameters.
our $In_loop;    ## no critic (Variables::ProhibitPackageVars)

sub install ($self) {

  # new() reads and parses the template (or takes it from a cache)
  $self->patch(
    'HTML::Template',
    'HTML::Template',
    'new',
    {
      # Escape hatch: an error of the template gets its frame before the
      # die handler sees it again, and captures it if it ends the program;
      # while perl unwinds is too late for that. See _in_template_frame.
      around => sub ($integration, $context, $orig, @args) {
        my $parse = $integration->fix_stacktrace
          ? sub {
            _in_template_frame(sub { $orig->(@args) }, @args[1 .. $#args]);
          }
          : sub { $orig->(@args) };
        return $integration->in_template_span(
          $integration->instrumentation($context),
          $integration->described_span(
            'template.parse', sub { _name_of_options(@args[1 .. $#args]) }
          ),
          $parse
        );
      },
    }
  );

  $self->patch(
    'HTML::Template',
    'HTML::Template',
    'output',
    {
      before => sub ($integration, $context, $template, @) {
        my $is_row = $In_loop;
        my $state  = { row => local_value(\$In_loop, 0) };
        return $state if $is_row;
        $state->{template} = $integration->start_template(
          $integration->instrumentation($context),
          $integration->described_span(
            RENDER_OP, sub { _name_of_template($template) }
          )
        );
        return $state;
      },
      after   => \&_template_done,
      finally => \&_end_template,
    }
  );

  $self->patch(
    'HTML::Template',
    'HTML::Template::LOOP',
    'output',
    {
      before => sub ($integration, $context, @) { local_value(\$In_loop, 1) }
    }
  );

  return;
}

# The template is no Perl code: the stack of an error in it (e.g. a syntax
# error) ends in the code calling new(), the same for all templates. A frame
# of the template, with the line where HTML::Template tells it, makes issues
# group by template, as for Template Toolkit.
sub _in_template_frame ($parse, @options) {
  return try_catch(
    $parse,
    sub ($error) {
      guarded(sub { _restore_throw($error, _options(@options)) })
        if _is_template_error($error);
      die $error;
    }
  );
}

# Of the template the call renders, if any
sub _template_done ($integration, $context, $state, $outcome) {
  $integration->template_done($context, $state->{template}, $outcome)
    if $state->{template};
  return;
}

sub _end_template ($integration, $context, $state, $outcome) {
  $integration->end_template($context, $state->{template}, $outcome)
    if $state->{template};
  return;
}

# HTML::Template keeps the options with lower case names in the object;
# templates from text or a file handle have no file name
sub _name_of_template ($template) {
  my $options = (reftype $template // '') eq 'HASH' && $template->{options};
  return __PACKAGE__->template_name(
    ref $options eq 'HASH' ? $options->{filename} : undef);
}

# The options of new() are pairs, their names case insensitive
sub _options (@options) {
  my %options;
  while (my ($name, $value) = splice @options, 0, 2) {
    $options{ lc $name } = $value if defined $name;
  }
  return \%options;
}

sub _name_of_options (@options) {
  return __PACKAGE__->template_name(_options(@options)->{filename});
}

# HTML::Template's own errors, not those of the application's code it
# calls (filters), which belong to that code
sub _is_template_error ($error) {
  return
       !ref $error
    && $error =~ /\AHTML::Template->new\(\) : /
    && $error !~ /\A[^\n]* : fatal error occurred during filter call: /;
}

sub _restore_throw ($error, $options) {
  my ($path, $line) = $error =~ / at (.+?) : (?:line )?(\d+)[.!]/;
  my $frames = Sentry::Internal::Stacktrace::Registry->frames_for($error);
  restore_throw_in_template(
    $error,
    $frames // current_frames(),
    $frames && Sentry::Internal::Stacktrace::Registry->variables_for($error),
    _template_file($path, $options),
    $line
  );
  return;
}

# Errors name the path a template was found at: named relative to the
# directories of the option path, as for filename
sub _template_file ($path, $options) {
  return template_file(__PACKAGE__->template_name($options->{filename}))
    if !defined $path;
  return template_file(INLINE_TEMPLATE) if $path eq _FAKE_PATH;

  my $paths = $options->{path} // [];
  my $name  = name_below($path, ref $paths eq 'ARRAY' ? $paths->@* : $paths);
  return template_file($name // $path, $path);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::HTMLTemplate - Spans for HTML::Template

=head1 DESCRIPTION

Enabled by default. Records L<HTML::Template> (and subclasses such as
L<HTML::Template::Expr>) as spans named after the template file, as passed
to C<new> (C<filename>), or C<< <inline> >> for templates from text, an
array or a file handle. Template content and parameters are never recorded.

=over

=item * C<template.parse>: C<new>, which reads and parses the template and
its C<TMPL_INCLUDE>s, or takes it from one of HTML::Template's caches.

=item * C<template.render>: C<output>. The rows of a C<TMPL_LOOP> get no
spans of their own.

=back

Spans of code called while rendering (e.g. code references passed as
parameters) are children of the template's span. Return values and errors
of HTML::Template are unchanged. L<CGI::Application>'s C<load_tmpl> uses
HTML::Template by default and is covered; for L<HTML::Template::Pro> see
L<Sentry::Integration::HTMLTemplatePro>.

=head2 Stack traces

An error in a template (a syntax error, an unknown tag, a missing included
file) dies in C<new>, so that its stack trace ends in the code calling it,
often one render helper for all templates: Sentry, which groups errors by
the in-app frames of their stack trace, would put the errors of all
templates into one issue. With L</"fix_stacktrace">, the stack trace gets
a frame of the template as innermost frame (application code, see
L<Sentry::SDK/"in_app_include, in_app_exclude">), with module and file
name like the span (also an included template the error is in, relative
to the option C<path>), with the line where HTML::Template's message names
one, else none (e.g. for an unclosed C<TMPL_IF>), and the lines around it
of the file HTML::Template names (see
L<Sentry::SDK/"include_source_context">). Errors of filters
passed to C<new> are those of the filter's code and get no such frame.
To do so, C<new> catches the error and throws it again: a C<__DIE__>
handler that does not check C<$^S> sees it twice.

Errors of C<output> come from code references passed as parameters, whose
frames are in the stack trace, or are about them; HTML::Template does not
know a line there, and gets no frame.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 fix_stacktrace

Adds a frame of the template to the stack trace of errors of C<new>, see
L</"Stack traces">. Default: 1.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origin C<auto.template.html_template>
(see L<Sentry::Integration::Base/"origin">).

=back

=cut
