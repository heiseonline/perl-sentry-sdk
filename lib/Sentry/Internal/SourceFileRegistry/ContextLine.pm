package Sentry::Internal::SourceFileRegistry::ContextLine;
use Sentry::Internal::Base -base;

use List::Util qw(max min uniq);

has 'content';
has line_count => (default => 5);
has _lines => (
  is      => 'lazy',
  default => sub ($self) { [split(/\r?\n/, $self->content // '')] }
);

sub _get_lower_bound ($self, $line) {
  my $lower_bound = max(0, $line - $self->line_count);
  my $from        = $lower_bound - 1;
  my $to          = $line - 2;

  return [] if $to < 0;

  my @line_range = uniq(map { $_ >= 0 ? $_ : 0 } ($from .. $to));

  # Not grep over a slice: it aliases the elements, which creates those past
  # the end, and later contexts of the file would list them as lines
  my $lines = $self->_lines;
  return [grep {defined} map { $lines->[$_] } @line_range];
}

sub _get_upper_bound ($self, $line) {
  my $upper_bound = min($line + $self->line_count, scalar $self->_lines->@*);
  return [@{ $self->_lines }[$line .. $upper_bound - 1]];
}

# Lines count from 1: below, a negative index would take lines from the
# end of the file
sub get ($self, $line) {
  return { pre_context => [], context_line => undef, post_context => [] }
    if $line < 1;
  return {
    pre_context  => $self->_get_lower_bound($line),
    context_line => $self->_lines->[$line - 1],
    post_context => $self->_get_upper_bound($line),
  };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::SourceFileRegistry::ContextLine - Internal: the lines before, at and after a line of a source file

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Splits the
content of a source file into lines and returns C<line_count> lines of
context around a line, for L<Sentry::Internal::SourceFileRegistry>.

=cut
