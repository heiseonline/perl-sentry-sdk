package Sentry::Stacktrace::Registry;
use Sentry::Base;

use Hash::Util::FieldHash qw(fieldhash);
use List::Util            qw(all any first);
use Scalar::Util          qw(refaddr);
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

# Counts the entries made, so that a rethrow can tell a throw of the code
# it ran from an older one
my $Serial = 0;

# While the SDK rethrows an exception of code it ran: the serial before
# that code began, see rethrow
our $Rethrowing_since;    ## no critic (Variables::ProhibitPackageVars)

my @Entries;

# A field hash forgets references with the exception
fieldhash my %By_reference;

# The string exception an object was made of, see record_wrapping
fieldhash my %Wrapped_message;

# See record_template_files
fieldhash my %Template_files;

# Frames in caller() layout, innermost (the die) first. $variables returns
# the variables of the frames (see Sentry::Stacktrace::LocalVariables): only
# called for a new throw, a rethrow keeps those of the original one.
sub record ($package, $exception, $frames, $variables = undef) {
  my $existing = _entry_for($exception);
  my $entry
    = $existing
    && ( !$existing->{frames}
      || _is_rethrown_by_sdk($existing)
      || _is_rethrow($exception, $existing->{frames}, $frames))
    ? $existing
    : {};
  if (!$entry->{frames}) {
    $entry->{frames}    = $frames;
    $entry->{variables} = $variables && $variables->();
  }
  _store($exception, $entry);
  return;
}

# For the SDK's code that caught an exception of code it ran (e.g. to
# finish a span) and passes it on: no new throw, though the die handlers
# in between may make it look like one. $since is the serial from before
# the code ran: an entry older than that is not this exception's throw
# (e.g. the code hid the die handler).
sub rethrow ($package, $exception, $since) {
  local $Rethrowing_since = $since;    ## no critic (Variables::ProhibitLocalVars)
  die $exception;
}

sub serial ($package) { return $Serial }

sub _is_rethrown_by_sdk ($entry) {
  return defined $Rethrowing_since && $entry->{serial} > $Rethrowing_since;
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

# A die handler replaced the string exception $message by $object, which
# says no more than the string (Mojolicious's Mojo::Exception). Kept apart
# from the throws, which a rethrow of the object may replace.
sub record_wrapping ($package, $object, $message) {
  $Wrapped_message{$object} = $message;
  return;
}

# Template integrations name templates in the frames of exception objects
# of the template engine (Mojo::Exception) by their name, as strings: the
# frames belong to the application, too. The files of those templates,
# Sentry::Stacktrace::TemplateFile by the name in the frames.
sub record_template_files ($package, $exception, $files) {
  $Template_files{$exception}
    = { ($Template_files{$exception} // {})->%*, $files->%* };
  return;
}

sub template_files_for ($package, $exception) {
  return ref $exception ? $Template_files{$exception} : undef;
}

sub wrapped_message ($package, $exception) {
  return ref $exception ? $Wrapped_message{$exception} : undef;
}

# What an integration found out about the type of the exception thrown last
# with this value, e.g. the SQLSTATE of a DBI error, which a string does
# not tell
sub record_type ($package, $exception, $type) {
  my $entry = _entry_for($exception);
  _store($exception, $entry = {}) if !$entry;
  $entry->{type} = $type;
  return;
}

sub type_for ($package, $exception) {
  my $entry = _entry_for($exception);
  return $entry && $entry->{type};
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
  $entry->{serial} //= ++$Serial;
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
  @Entries         = ();
  %By_reference    = ();
  %Wrapped_message = ();
  return;
}

# Catching needs an eval, so a rethrow happens further out than the original
# die, on the same path: apart from the dies themselves, the rethrowing stack
# is a proper suffix of the original one. Try::Tiny and Sentry::Try call
# catch blocks from their own frames, which are not part of the original
# stack.
use constant _CATCHING_PACKAGES =>
  { map { ($_ => 1) } qw(Try::Tiny Sentry::Try) };

sub _is_rethrow ($exception, $original, $rethrown) {
  return _is_rethrow_further_out($original, $rethrown)
    || _is_rethrow_from_catch_block($exception, $original, $rethrown);
}

# Compared from the innermost frame of the rethrow on, which differs first
# for another throw at the same depth (e.g. in a loop): asked at every die
# of a message thrown before
sub _is_rethrow_further_out ($original, $rethrown) {
  my @original = _callers($original);
  my @outer    = _callers($rethrown);
  return !!0 if @outer >= @original;

  my $offset = @original - @outer;
  return
    all { _is_same_place($outer[$_], $original[$offset + $_]) } 0 .. $#outer;
}

# The catch block is called by the same try (or try_catch) call that ran the
# block the exception was thrown in, from no deeper than that: the rethrow's
# path need not be shorter, e.g. in a catch block of an outer try. The
# original went through the eval of that call, the rethrow did not. The
# same call in a later round of a loop has the same place, so the catch
# block must also have been handed this very exception: a new throw of the
# same message there, or in a sibling function, is no rethrow.
sub _is_rethrow_from_catch_block ($exception, $original, $rethrown) {
  my (undef, @rethrowing) = $rethrown->@*;
  my $catch_block = _catch_block_index(\@rethrowing) // return !!0;
  my @outer       = @rethrowing[$catch_block + 1 .. $#rethrowing];

  my (undef, @callers) = $original->@*;
  my $in_try_call = @callers - @outer - 1;
  return !!0 if $in_try_call < 0 || !_is_catching_eval($callers[$in_try_call]);
  my @try_call = @callers[$in_try_call + 1 .. $#callers];
  return !!0
    if any { _location($outer[$_]) ne _location($try_call[$_]) } 0 .. $#outer;

  my $handed = _live_arguments($rethrowing[$catch_block]) // return !!0;
  return _is_same($handed->[0], $exception);
}

# The innermost catch block the die is in. Try blocks run in the eval of
# the catching package, catch blocks are called after it.
sub _catch_block_index ($callers) {
  return first {
         _CATCHING_PACKAGES->{ $callers->[$_][0] }
      && !_is_catching_eval($callers->[$_])
      && !_is_catching_eval($callers->[$_ + 1] // [])
  } 0 .. $callers->$#*;
}

# The arguments of the call of $frame on the current stack (the die handler
# records while it runs), undef if it is not on it
sub _live_arguments ($frame) {
  my $location = _location($frame);
  for (my $level = 1;; $level++) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    my @caller = _caller_with_arguments($level) or return undef;

    # Only read here, as perl's interface for the arguments of a frame
    return [@DB::args] if _location(\@caller) eq $location;    ## no critic (Variables::ProhibitPackageVars)
  }
}

# caller sets @DB::args only when called from package DB
sub _caller_with_arguments ($level) {

  package DB;    ## no critic (Modules::ProhibitMultiplePackages)
  return caller $level + 1;
}

sub _is_same ($handed, $exception) {
  return
      ref $exception
    ? ref $handed && refaddr $handed == refaddr $exception
    : !ref $handed && defined $handed && $handed eq $exception;
}

sub _is_catching_eval ($frame) {
  return ($frame->[Sentry::Stacktrace::CALLER_SUBROUTINE] // '') eq '(eval)'
    && !!_CATCHING_PACKAGES->{ $frame->[0] };
}

# Calls into Carp are part of the die: `croak $exception` rethrows it
use constant _DYING_PACKAGES => { map { ($_ => 1) } qw(Carp CGI::Carp) };

sub _callers ($frames) {
  my (undef, @callers) = $frames->@*;
  shift @callers while @callers && _calls_dying_package($callers[0]);
  return grep { !_CATCHING_PACKAGES->{ $_->[0] } } @callers;
}

sub _is_same_place ($frame, $other) {
  return
    all { ($frame->[$_] // '') eq ($other->[$_] // '') }
    0 .. Sentry::Stacktrace::CALLER_SUBROUTINE;
}

sub _calls_dying_package ($frame) {
  my ($called)
    = ($frame->[Sentry::Stacktrace::CALLER_SUBROUTINE] // '')
    =~ /\A(.+)::[^:]+\z/;
  return defined $called && exists _DYING_PACKAGES->{$called};
}

# package, file, line and the called subroutine locate a call
sub _location ($frame) {
  return join "\0", $frame->@[0 .. Sentry::Stacktrace::CALLER_SUBROUTINE];
}

1;

=encoding utf8

=head1 NAME

Sentry::Stacktrace::Registry - Internal: where recent exceptions were thrown

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Remembers
the call stack of recently thrown exceptions that carry none themselves
(recorded by L<Sentry::Integration::DieHandler>), the variables of its
frames, whether an exception was captured since, so that a rethrown
exception is not reported twice, the types integrations found out (e.g. of
DBI errors) and the string exceptions a die handler wrapped in objects.

=cut
