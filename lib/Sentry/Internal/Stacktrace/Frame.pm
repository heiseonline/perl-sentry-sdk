package Sentry::Internal::Stacktrace::Frame;
use Sentry::Internal::Base -base;

use Sentry::Internal::JSON               qw(false true);
use Sentry::Internal::SourceFileRegistry ();

# abs_path is the file as perl knows it, filename its display name; a
# template's frame may have no file and no line
has [qw(module abs_path filename line function in_app vars)];
has include_source_context => 1;
has _source_file_registry  => sub { Sentry::Internal::SourceFileRegistry->new };

sub to_payload ($self) {
  my %frame = (
    in_app   => $self->in_app ? true : false,
    filename => $self->filename,
    $self->_has_source_context
    ? $self->_source_file_registry->get_context_lines($self->abs_path,
      $self->line)->%*
    : (),
  );

  # Templates may have neither file nor known line, code outside of any
  # subroutine has no function, that of main no module. Sentry takes null
  # as missing.
  my %optional = (
    module   => $self->module,
    abs_path => $self->abs_path,
    lineno   => $self->line,
    function => $self->function,
    vars     => $self->vars,
  );
  $frame{$_} = $optional{$_} for grep { defined $optional{$_} } keys %optional;

  return \%frame;
}

# Line 0 would be the last line of the file
sub _has_source_context ($self) {
  return
       $self->include_source_context
    && defined $self->abs_path
    && ($self->line // 0) > 0;
}

sub TO_JSON ($self) {
  return $self->to_payload;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Stacktrace::Frame - Internal: one frame of a stack trace

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A frame of
a L<Sentry::Internal::Stacktrace> as sent to Sentry: module, file, line, function,
whether it is application code, the values of its variables (see
L<Sentry::SDK/"include_local_variables">) and, unless disabled by
L<Sentry::SDK/"include_source_context">, the surrounding source lines.

=cut
