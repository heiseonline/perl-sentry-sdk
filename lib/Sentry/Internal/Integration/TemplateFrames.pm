package Sentry::Internal::Integration::TemplateFrames;
use Sentry::Internal::Base;

use Exporter                                   qw(import);
use File::Spec                                 ();
use Sentry::Internal::Stacktrace               ();
use Sentry::Internal::Stacktrace::Registry     ();
use Sentry::Internal::Stacktrace::TemplateFile ();

our @EXPORT_OK = qw(current_frames name_below rendered_template_file
  restore_throw_in_template template_file
  INLINE_TEMPLATE RENDER_OP UNKNOWN_TEMPLATE);

# The span op of rendering, and the names of templates that are no file
# and of those the SDK cannot tell
use constant {
  RENDER_OP        => 'template.render',
  INLINE_TEMPLATE  => '<inline>',
  UNKNOWN_TEMPLATE => '<unknown>',
};

# Without the frames of the SDK, which the innermost ones are
sub current_frames () {
  my $frames = Sentry::Internal::Stacktrace->from_caller->caller_frames;
  shift $frames->@*
    while $frames->@*
    && Sentry::Internal::Stacktrace->is_sdk_package($frames->[0][0]);
  return $frames;
}

# Template engines find a template by its name in a list of directories:
# the name of the file a template was found at, undef if it is in none
sub name_below ($file, @directories) {
  for my $directory (grep { defined && !ref } @directories) {
    my $prefix = File::Spec->canonpath($directory);
    $prefix = $prefix eq '.' ? '' : "$prefix/";
    next if substr($file, 0, length $prefix) ne $prefix;

    my $name = substr $file, length $prefix;
    return $name if File::Spec->catfile($directory, $name) eq $file;
  }
  return undef;
}

# The exception came from the template $file (a
# Sentry::Internal::Stacktrace::TemplateFile) at $line (undef if unknown), which is no
# Perl code and so not on the stack: its frame becomes the innermost one,
# with the name as module, too (see
# Sentry::Integration::TemplateToolkit::_template_frames). In caller()
# layout, the frame outside of it names the code containing it, none.
sub restore_throw_in_template ($exception, $frames, $variables, $file, $line) {
  my @frames = map { [$_->@*] } $frames->@*;
  $frames[0][Sentry::Internal::Stacktrace::CALLER_SUBROUTINE] = '' if @frames;
  Sentry::Internal::Stacktrace::Registry->restore_throw($exception,
    [[$file->name, $file, $line, ''], @frames], $variables);
  return;
}

# The file the engine read, absolute: the working directory may change
# until the event is sent. Taken from a message (or code) naming it, which
# may name any file.
sub template_file ($name, $path = undef) {
  return Sentry::Internal::Stacktrace::TemplateFile->new(
    name => $name,
    path => defined $path ? File::Spec->rel2abs($path) : undef,
  );
}

# The file the engine rendered, as its API tells
sub rendered_template_file ($name, $path) {
  my $file = template_file($name, $path);
  $file->rendered(1);
  return $file;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::TemplateFrames - Internal: frames of templates

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What the
template integrations (L<Sentry::Integration::TemplateToolkit>,
L<Sentry::Integration::HTMLTemplate>) need to put the templates an error
came from into its stack trace, so that Sentry groups errors by template.

=cut
