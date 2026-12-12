package Sentry::Internal::Stacktrace::Frame;
use Sentry::Internal::Base -base;

use Sentry::DataScrubber                 ();
use Sentry::Internal::JSON               qw(false true);
use Sentry::Internal::SourceFileRegistry ();

# abs_path is the file as perl knows it, filename its display name; a
# template's frame may have no file and no line
has [qw(module abs_path filename function in_app vars)] => (is => 'rw');
has 'line';    # a number, see _line_number
has include_source_context => (default => 1);

# abs_path is a file a template engine rendered, which may have any name
has is_template => (is => 'rw', default => 0);
has source_file_registry =>
  (is => 'lazy', default => sub { Sentry::Internal::SourceFileRegistry->new });

# What scrubs its source context: that of the client's options
has source_scrubber =>
  (is => 'lazy', default => sub { Sentry::DataScrubber->new });

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->{line} = _line_number($self->{line});
  return $self;
}

sub line ($self, @value) {
  return $self->{line} if !@value;
  $self->{line} = _line_number($value[0]);
  return $self;
}

# Template engines name lines in their messages: as text, which JSON would
# send as such, while Relay takes only unsigned integers. Other text is no
# line, nor are digits beyond what a double holds exactly.
sub _line_number ($line) {
  return defined $line && $line =~ /\A[0-9]{1,15}\z/ ? 0+ $line : undef;
}

sub to_payload ($self) {
  my %frame = (
    in_app   => $self->in_app ? true : false,
    filename => $self->filename,
    $self->_has_source_context
    ? $self->source_file_registry->get_context_lines(
      $self->abs_path,    $self->line,
      $self->is_template, $self->source_scrubber
      )->%*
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

# Code of no line (0) has no source context, nor has that of no file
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
