package Sentry::Internal::Grouping;
use Sentry::Internal::Base;

use List::Util qw(any);

# Sentry groups the frames of platform perl by module (else file name) and
# function only: errors at different code of one subroutine, or of
# different anonymous subroutines of a package, end up in one issue. For
# the platforms in contextline_platforms (javascript, node, python, php,
# ruby) it also takes the frame's context line. This takes the same lines,
# picked as getsentry/sentry's src/sentry/grouping/strategies/newstyle.py
# does, for the fingerprint: the hash then tells apart what it would.

# Longer lines don't count (get_contextline_component)
use constant _MAX_LINE_LENGTH => 120;

# A frame equal to the one before in these is left out (_is_recursive_frame)
use constant _RECURSION_FIELDS => qw(
  abs_path package module filename function lineno colno
);

# The whitespace-normalized context lines of the frames Sentry groups the
# event by, outermost first; none for events without frames
sub context_lines($package, $event) {
  my @frames = map { _contributing_frames($_) } _stacktraces($event);

  # The frames of the application, if any, else all (the variants "app"
  # and "system")
  my @in_app = grep { $_->{in_app} } @frames;
  return grep { defined } map { _context_line($_) } @in_app ? @in_app : @frames;
}

# The strategy with the highest score that applies: exceptions (all of a
# chain), else threads (the one crashed, the one current or the only one),
# else the stack trace of the event
sub _stacktraces($event) {
  my $exceptions = _values($event->{exception});
  return map { $_->{stacktrace} // () } $exceptions->@* if $exceptions->@*;

  my $threads = _values($event->{threads});
  for my $candidates (
    [grep { $_->{crashed} } $threads->@*],
    [grep { $_->{current} } $threads->@*],
    $threads,
  ) {
    return $candidates->[0]{stacktrace} // () if $candidates->@* == 1;
  }
  return $event->{stacktrace} // ();
}

sub _values($interface) {
  my $values = ref $interface eq 'HASH' ? $interface->{values} : $interface;
  return [grep { ref eq 'HASH' } ref $values eq 'ARRAY' ? $values->@* : ()];
}

sub _contributing_frames($stacktrace) {
  my $frames = ref $stacktrace eq 'HASH' && $stacktrace->{frames};
  return () if ref $frames ne 'ARRAY';
  my ($previous, @contributing);
  for my $frame (grep { ref eq 'HASH' } $frames->@*) {
    push @contributing, $frame
      if !$previous || !_is_recursion($frame, $previous);
    $previous = $frame;
  }
  return @contributing;
}

sub _is_recursion($frame, $previous) {
  return !any {
    ($frame->{$_} // "\0") ne ($previous->{$_} // "\0")
  } _RECURSION_FIELDS;
}

sub _context_line($frame) {
  my $line = $frame->{context_line};
  return undef if !defined $line || length $line > _MAX_LINE_LENGTH;
  my $normalized = join ' ', split ' ', $line;
  return length $normalized ? $normalized : undef;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Grouping - Internal: the code Sentry would group an event by

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
context lines of the frames that Sentry groups an event by, as Sentry takes
them for platforms whose source code it trusts, but not for perl. See
L<Sentry::SDK/"group_by_context_line">.

=cut
