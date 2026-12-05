package Sentry::Stacktrace::Frame;
use Sentry::Base -base;

use Sentry::JSON               qw(false true);
use Sentry::SourceFileRegistry ();

# abs_path is the file as perl knows it, filename its display name
has [qw(module abs_path filename line function in_app vars)];
has include_source_context => 1;
has _source_file_registry  => sub { Sentry::SourceFileRegistry->new };

sub to_payload ($self) {
  my %frame = (
    in_app   => $self->in_app ? true : false,
    abs_path => $self->abs_path,
    filename => $self->filename,
    lineno   => $self->line,
    module   => $self->module,
    $self->include_source_context
    ? $self->_source_file_registry->get_context_lines($self->abs_path,
      $self->line)->%*
    : (),
  );

  # Code outside of any subroutine
  $frame{function} = $self->function if defined $self->function;
  $frame{vars}     = $self->vars     if defined $self->vars;

  return \%frame;
}

sub TO_JSON ($self) {
  return $self->to_payload;
}

1;

=encoding utf8

=head1 NAME

Sentry::Stacktrace::Frame - Internal: one frame of a stack trace

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A frame of
a L<Sentry::Stacktrace> as sent to Sentry: module, file, line, function,
whether it is application code, the values of its variables (see
L<Sentry::SDK/"include_local_variables">) and, unless disabled by
L<Sentry::SDK/"include_source_context">, the surrounding source lines.

=cut
