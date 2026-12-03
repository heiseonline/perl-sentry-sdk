package Sentry::Stacktrace::Registry;
use Sentry::Base;

use Hash::Util::FieldHash qw(fieldhash);
use List::Util            qw(all);
use Sentry::Stacktrace    ();

# Remembers the call stacks of recently thrown exceptions that carry none
# themselves. Strings have no identity, so a later capture_exception($@)
# finds their stack by comparing the message; references (objects without a
# stack trace, e.g. Template::Exception, or plain hashes) by identity.
#
# The same exception is thrown again on a rethrow (`die $@`), which must keep
# the stack of the place where it was raised, but also by another throw
# (`die "failed\n"` at two places, an exception object kept in a constant),
# which must replace it.

use constant _MAX_ENTRIES => 20;

my @Entries;

# A field hash forgets references with the exception
fieldhash my %By_reference;

# Frames in caller() layout, innermost (the die) first
sub record ($package, $exception, $frames) {
  if (ref $exception) {
    my $existing = $By_reference{$exception};
    $By_reference{$exception} = $frames
      if !$existing || !_is_rethrow($existing, $frames);
    return;
  }

  my $message    = $exception;
  my ($existing) = grep { $_->{message} eq $message } @Entries;
  @Entries = grep { $_ != ($existing // 0) } @Entries;

  push @Entries,
    $existing && _is_rethrow($existing->{frames}, $frames)
    ? $existing
    : { message => $message, frames => $frames };
  shift @Entries while @Entries > _MAX_ENTRIES;

  return;
}

sub frames_for ($package, $exception) {
  return $By_reference{$exception} if ref $exception;

  my ($entry) = grep { $_->{message} eq $exception } @Entries;
  return $entry && $entry->{frames};
}

sub clear ($package) {
  @Entries      = ();
  %By_reference = ();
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
