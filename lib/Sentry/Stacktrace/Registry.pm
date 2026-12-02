package Sentry::Stacktrace::Registry;
use Sentry::Base;

use List::Util         qw(all);
use Sentry::Stacktrace ();

# Remembers the call stacks of recently thrown string exceptions. Strings
# have no identity, so a later capture_exception($@) finds its stack by
# comparing the message.
#
# The same message is thrown again on a rethrow (`die $@`), which must keep
# the stack of the place where the exception was raised, but also by another
# throw (`die "failed\n"` at two places, or the same place reached on another
# path), which must replace it.

use constant _MAX_ENTRIES => 20;

my @Entries;

# Frames in caller() layout, innermost (the die) first
sub record ($package, $message, $frames) {
  my ($existing) = grep { $_->{message} eq $message } @Entries;
  @Entries = grep { $_ != ($existing // 0) } @Entries;

  push @Entries,
    $existing && _is_rethrow($existing->{frames}, $frames)
    ? $existing
    : { message => $message, frames => $frames };
  shift @Entries while @Entries > _MAX_ENTRIES;

  return;
}

sub frames_for ($package, $message) {
  my ($entry) = grep { $_->{message} eq $message } @Entries;
  return $entry && $entry->{frames};
}

sub clear ($package) {
  @Entries = ();
  return;
}

# Catching needs an eval, so a rethrow happens further out than the original
# die, on the same path: apart from the dies themselves, the rethrowing stack
# is a proper suffix of the original one. Try::Tiny and Sentry::Try call
# catch blocks from their own frames, which are not part of the original
# stack.
use constant _CATCHING_PACKAGES =>
  { map { ($_ => 1) } qw(Try::Tiny Sentry::Try) };

sub _is_rethrow ($original, $rethrown) {
  my @original = _call_path($original);
  my @outer    = _call_path($rethrown);
  return 0 if @outer >= @original;

  my @tail = @original[@original - @outer .. $#original];
  return all { $outer[$_] eq $tail[$_] } 0 .. $#outer;
}

sub _call_path ($frames) {
  my (undef, @callers) = $frames->@*;
  return
    # package, file, line and the called subroutine locate a call
    map { join "\0", $_->@[0 .. Sentry::Stacktrace::CALLER_SUBROUTINE] }
    grep { !_CATCHING_PACKAGES->{ $_->[0] } } @callers;
}

1;
