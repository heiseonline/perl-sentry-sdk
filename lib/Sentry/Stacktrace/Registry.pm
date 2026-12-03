package Sentry::Stacktrace::Registry;
use Sentry::Base;

use Hash::Util::FieldHash qw(fieldhash);
use List::Util            qw(all first);
use Sentry::Stacktrace    ();

# Remembers the throws of recent exceptions: the call stack, for exceptions
# that carry none themselves, and whether the exception was reported to
# Sentry since. Strings have no identity, so a later capture_exception($@)
# finds their throw by comparing the message; references (objects without a
# stack trace, e.g. Template::Exception, or plain hashes) by identity.
#
# The same exception is thrown again on a rethrow (`die $@`), which must keep
# the throw of the place where it was raised, but also by another throw
# (`die "failed\n"` at two places, an exception object kept in a constant),
# which is a new one.

use constant _MAX_ENTRIES => 20;

my @Entries;

# A field hash forgets references with the exception
fieldhash my %By_reference;

# Frames in caller() layout, innermost (the die) first. $variables returns
# the variables of the frames (see Sentry::Stacktrace::LocalVariables): only
# called for a new throw, a rethrow keeps those of the original one.
sub record ($package, $exception, $frames, $variables = undef) {
  my $existing = _entry_for($exception);
  my $entry
    = $existing
    && (!$existing->{frames} || _is_rethrow($existing->{frames}, $frames))
    ? $existing
    : {};
  if (!$entry->{frames}) {
    $entry->{frames}    = $frames;
    $entry->{variables} = $variables && $variables->();
  }
  _store($exception, $entry);
  return;
}

sub frames_for ($package, $exception) {
  my $entry = _entry_for($exception);
  return $entry && $entry->{frames};
}

sub variables_for ($package, $exception) {
  my $entry = _entry_for($exception);
  return $entry && $entry->{variables};
}

# A framework that handed the exception to an error handler knows that the
# handler's `die $error` rethrows it, which record cannot tell from a new
# throw: the handler runs outside the stack the exception was thrown in.
sub restore_throw ($package, $exception, $frames, $variables = undef) {
  my $entry = _entry_for($exception) // {};
  $entry->@{qw(frames variables)} = ($frames, $variables);
  _store($exception, $entry);
  return;
}

# The exception was captured: rethrowing it must not report it again. One
# captured before it is thrown (`capture_exception($e); die $e`) has no
# throw yet; its first throw is this one.
sub mark_reported ($package, $exception) {
  my $entry = _entry_for($exception);
  _store($exception, $entry = {}) if !$entry;
  $entry->{reported} = 1;
  return;
}

# Whether the exception was captured since it was thrown
sub is_reported ($package, $exception) {
  my $entry = _entry_for($exception);
  return !!($entry && $entry->{reported});
}

# Whether the exception was thrown or captured recently
sub knows ($package, $exception) {
  return !!_entry_for($exception);
}

# The recently thrown or captured message $text is or ends with, the
# latest one first: log lines like "Request failed: $@" carry the
# exception. Only messages naming the place perl added (" at FILE line N.")
# are distinct enough to be found at the end of another text: "timeout\n"
# would be found in "connect timeout\n".
sub message_ending ($package, $text) {
  for my $entry (reverse @Entries) {
    my $message = $entry->{message};
    return $message if $text eq $message;

    my $length = length $message;
    return $message
      if length $text > $length
      && substr($text, -$length) eq $message
      && $message =~ /\A\S.* at .+ line \d+\.\n\z/s
      && substr($text, -$length - 1, 1) =~ /\s/;
  }
  return undef;
}

# The latest message last, the oldest one is forgotten
sub _store ($exception, $entry) {
  return $By_reference{$exception} = $entry if ref $exception;

  $entry->{message} = $exception;
  @Entries = ((grep { $_->{message} ne $exception } @Entries), $entry);
  shift @Entries while @Entries > _MAX_ENTRIES;
  return;
}

sub _entry_for ($exception) {
  return
    ref $exception ? $By_reference{$exception} : _entry_for_message($exception);
}

sub _entry_for_message ($message) {
  return first { $_->{message} eq $message } @Entries;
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

=encoding utf8

=head1 NAME

Sentry::Stacktrace::Registry - Internal: where recent exceptions were thrown

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Remembers
the call stack of recently thrown exceptions that carry none themselves
(recorded by L<Sentry::Integration::DieHandler>), the variables of its
frames, and whether an exception was captured since, so that a rethrown
exception is not reported twice.

=cut
