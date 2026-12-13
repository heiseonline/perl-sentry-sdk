package Sentry::Internal::Stacktrace::TemplateFile;
use Sentry::Internal::Base -base;

# The file of a frame in caller() layout that is a template's, only in
# frames of the SDK: code comparing frames sees the name
use overload '""' => sub ($self, @) { $self->name }, fallback => 1;

# name: as the template engine names it, e.g. relative to its search path.
# path: the file the engine read, undef if it read none (text, a DATA
# section) or the integration cannot tell: the name is no path to look up.
has [qw(name path)];

# The engine rendered the file at path, as the integration knows from its
# API, not from a message or code naming it: it is read whatever its name
# (see Sentry::Internal::SourceFileRegistry)
has rendered => (is => 'rw', default => false);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Stacktrace::TemplateFile - Internal: the template a stack frame is in

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Put by
the template integrations in place of the file name of frames in
C<caller()> layout that the SDK keeps (see
L<Sentry::Internal::Stacktrace::Registry>), never into those of exception objects: L<Sentry::Internal::Stacktrace> names the frame after the
template and takes the source context from the template's file, if it
has one, never from a file of the working directory named like it.

=cut
