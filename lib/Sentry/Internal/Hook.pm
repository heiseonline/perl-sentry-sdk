package Sentry::Internal::Hook;
use Sentry::Internal::Base;

use Exporter                 qw(import);
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try    qw(try_catch);

our @EXPORT_OK = qw(call_hook returned_event);

# A failing hook of the application must not break capturing: what it was
# given is dropped, with an error in the log
sub call_hook ($name, $hook, $data, $hint, $what = 'the event') {
  return try_catch(
    sub { (scalar $hook->($data, $hint), !!0) },
    sub ($error) {
      logger->error("$name failed, dropping $what: $error");
      return (undef, !!1);
    }
  );
}

# What processors and hooks of events return: the event, or undef to drop
# it. Anything else would break the steps after them.
sub returned_event ($result) {
  die "it returned no event\n" if defined $result && ref $result ne 'HASH';
  return $result;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Hook - Internal: calls the application's before_send hooks

=head1 SYNOPSIS

  use Sentry::Internal::Hook qw(call_hook);

  my ($result, $failed)
    = call_hook(before_send => $hook, $event, \%hint);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<call_hook($name, $hook, $data, $hint, $what)> calls the hook with data
and hint in scalar context and returns its result and whether it died. If
it dies, the error is logged naming the hook and what is dropped
(C<$what>, default "the event").

C<returned_event($result)> returns what a processor or hook of events
returned if it is an event (a hash) or undef, and dies otherwise.

=cut
