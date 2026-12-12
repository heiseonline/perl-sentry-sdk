package Sentry::Integration::DieHandler;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);

use B                                        ();
use Carp                                     qw(croak);
use Hash::Util::FieldHash                    qw(fieldhash);
use Scalar::Util                             qw(weaken);
use Sub::Util                                ();
use List::Util                               qw(any);
use Sentry::Internal::Client::Cores          ();
use Sentry::Internal::Exception              ();
use Sentry::Internal::Guard                  ();
use Sentry::Internal::Process                ();
use Sentry::Scope                            ();
use Sentry::Internal::ReleaseHealth::Session qw(CRASHED);
use Sentry::Internal::Stacktrace             ();
use Sentry::Internal::ReportedExceptions     ();
use Sentry::Internal::Unhandled              ();
use Sentry::Internal::Stacktrace::Registry   ();
use Sentry::Internal::Signal              qw(is_skipped_running signal_handler);
use Sentry::Internal::Try                 qw(try_catch);
use Sentry::Instrumentation::Web::Request ();

has capture_uncaught => (default => 1);

# Spec: telemetry/errors/#mechanism-type-naming
use constant _UNCAUGHT_MECHANISM => 'auto.perl.uncaught_exception';

# Perl's string exceptions, and objects of classes that keep none, carry no
# stack trace. Record it when they are thrown, so that capturing them later
# reports where they were raised. An exception no eval catches ends the
# program: it is captured.
#
# The exception itself is left untouched: code catching it must not notice
# the SDK (`ref $@`, `$@ eq ...`). A handler installed before is called
# afterwards.
my $Handler;     # ours, once installed
my $Replaced;    # the handler that was in effect before the SDK's

# Every handler of ours, also those in_front sets for a while: one in front
# already needs no other, which would record each die twice
fieldhash my %Ours;

# autodie names the place of its exceptions as perl does, without the
# final dot
Sentry::Internal::Exception->register_adapter(
  'autodie::exception',
  value => sub ($exception) {
    Sentry::Internal::Exception::without_place($exception->message,
      dot_optional => 1);
  }
);

# Set while an integration rethrows an exception it reported
our $Rethrowing_reported = 0;    ## no critic (Variables::ProhibitPackageVars)

# The first exception ending the program decides: compiling and END blocks
# die again with messages of their own ("BEGIN failed--compilation aborted")
my $Program_ends = 0;

# Puts back the handler from before the SDK if one of ours is in effect
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_INSTALLED,
  __PACKAGE__,
  sub {
    my $current = $SIG{__DIE__};
    $SIG{__DIE__} = $Replaced    ## no critic (Variables::RequireLocalizedPunctuationVars)
      if ref $current && $Ours{$current};
    undef $_ for $Handler, $Replaced;
    $Program_ends = 0;
  }
);

# Subroutines dying with a message made of the exception in $@: name =>
# what precedes it, see register_rethrowing_sub
my %Rethrowing_prefixes;

sub setup_once ($self) {
  my $current = $SIG{__DIE__};
  $Replaced     = $current if !(ref $current && $Ours{$current});
  $Handler      = _handler_before($current);
  $SIG{__DIE__} = $Handler;                                         ## no critic (Variables::RequireLocalizedPunctuationVars)
  $self->activate;
  return;
}

sub _handler_before ($previous) {
  my $handed_over;    # weak: the exception, kept while the handler has it
  my $handler = sub {
    my ($exception) = @_;
    my $previous_code = signal_handler($previous);

    # The handler runs in place of this one (see below): perl before 5.42
    # calls this one for the handler's own dies, which reach no handler
    # from 5.42 on, nor without the SDK
    return
         if defined $handed_over
      && $previous_code
      && B::svref_2object($previous_code)->DEPTH
      && _is_handed_over($previous_code, $handed_over);

    # The innermost frame is the die itself
    _on_die($exception, Sentry::Internal::Stacktrace->frames_from_caller)
      if defined $exception;

    # As perl: before 5.42 it calls no die handler that is running
    # already, e.g. CGI::Carp's die dying with the message it decorated,
    # which would be decorated twice; from 5.42 on it does
    return if !$previous_code || is_skipped_running($previous_code);
    return _wrapping_by_mojolicious($previous_code, @_)
      if defined $exception
      && !ref $exception
      && _is_mojolicious($previous_code);

    # In place of this one: the handler sees the stack (caller) and $^S as
    # if perl called it, e.g. Plack::Middleware::StackTrace takes the place
    # off the message by caller(). Perl (or the SDK's relay) frees the
    # exception passed once the handler returned.
    weaken($handed_over = \$_[0]) if @_;
    goto &$previous_code;
  };
  $Ours{$handler} = 1;
  return $handler;
}

use constant _CALLER_HAS_ARGS => 4;

# Whether $code runs with the exception it was handed over as its first
# argument: kept alive elsewhere, e.g. by the handler, the exception is no
# longer handed over once the handler returned, and CGI::Carp's die called
# directly again is the application's die. @DB::args keeps arguments
# shifted off.
sub _is_handed_over ($code, $exception_ref) {
  my $name = Sub::Util::subname($code);
  for (my $level = 1;; $level++) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    my @frame = do {

      package DB;                     ## no critic (Modules::ProhibitMultiplePackages)
      caller $level;
    };
    return !!0 if !@frame;
    next
      if $frame[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE] ne $name
      || !$frame[_CALLER_HAS_ARGS];
    ## no critic (Variables::ProhibitPackageVars)
    return !!1 if @DB::args && \$DB::args[0] == $exception_ref;
  }
}

# Mojolicious's handler wraps every string exception in a Mojo::Exception,
# which tells no more than the string. Its die is caught to remember which
# string it wrapped: perl calls no die handler for it (from 5.42 on, none
# at all while one runs). The eval would tell other handlers that they run
# inside one ($^S, CGI::Carp's ineval); Mojolicious's does not ask.
sub _is_mojolicious ($code) {
  my $stash = B::svref_2object($code)->STASH;
  return $stash->can('NAME') && $stash->NAME eq 'Mojolicious';
}

sub _wrapping_by_mojolicious ($code, $exception, @rest) {
  my ($ok, $replacement);
  {
    local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
    $ok          = eval { $code->($exception, @rest); 1 };
    $replacement = $@;
  }
  return if $ok;

  guarded(sub {
    Sentry::Internal::Stacktrace::Registry->record_wrapping($replacement,
      $exception)
      if ref $replacement eq 'Mojo::Exception'
      && ($replacement->message // '') eq $exception;
  });
  die $replacement;
}

# A failure of the SDK must not replace the exception. perl ends the
# program with $! or $? as exit status, if set.
sub _on_die ($exception, $frames) {
  local ($!, $?);    ## no critic (Variables::RequireInitializationForLocalVars)
      # The exception a registered subroutine caught, before code of the SDK
      # may run an eval
  my $caught          = $@;
  my $catching_height = Sentry::Internal::Stacktrace->catching_height($frames);
  Sentry::Internal::Guard->thrown($exception, $catching_height);

  my $ends_program
    = !$Program_ends && defined $catching_height && !$catching_height;
  guarded(sub {
    $exception = _without_cgi_carp_stamp($exception) if $ends_program;
    my $local_variables
      = Sentry::Internal::Client::Cores->current->local_variables;
    Sentry::Internal::Stacktrace::Registry->record($exception, $frames,
      $local_variables && sub { $local_variables->capture($frames) });

    # Also when the application rethrows it once more. Before its wrapping
    # is recorded: the exception in $@ it may wrap was not reported with it.
    Sentry::Internal::ReportedExceptions->mark($exception,
      Sentry::Scope->get_isolation_scope)
      if $Rethrowing_reported;
    _record_wrapping($exception, $caught, $frames) if !ref $exception;

    _end_program($exception) if $ends_program;
  });
  return;
}

# A registered subroutine dies with a message made of the exception it
# caught, which is in $@ until perl sets it to the message. A message made
# of another text, e.g. with an exception an earlier eval left, or of one
# not seen thrown, which has no stack (the message has that of the
# wrapper), is reported as it is.
sub _record_wrapping ($message, $caught, $frames) {
  my $in         = $frames->[1] or return;
  my $subroutine = $in->[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE];
  my $prefix     = $Rethrowing_prefixes{$subroutine} or return;
  return
    if !defined $caught
    || !Sentry::Internal::Stacktrace::Registry->frames_for($caught);
  my ($text) = $message =~ /$prefix(.*)\z/s or return;
  Sentry::Internal::Stacktrace::Registry->record_wrapping($message, $caught)
    if _is_text_of($text, $caught, $frames->[0]);
  return;
}

# The text perl made of the exception, maybe with the place it appends to a
# message without newline. Stringifying an object runs its code: once more
# for the same text, unless it changed or died.
sub _is_text_of ($text, $exception, $die) {
  my $stringified
    = ref $exception
    ? try_catch(sub {"$exception"}, sub ($) {undef})
    : $exception;
  return !!0 if !defined $stringified || rindex($text, $stringified, 0) != 0;

  my $place = substr $text, length $stringified;
  my ($file, $line) = $die->@[1, 2];
  return $place eq ''
    || $place
    =~ /\A at \Q$file\E line $line(?:, <[^\n]*> (?:line|chunk) \d+)?\.\n\z/;
}

# Code of the SDK around the application (e.g. a framework's request) that
# captures the exceptions it fails with learns about it while perl unwinds
# (see Sentry::Internal::Guard), with the request's data: it captures this one, too
sub _end_program ($exception) {
  $Program_ends = 1;
  Sentry::Internal::Process->dies;
  _capture_uncaught($exception)
    if !Sentry::Internal::Guard->hand_over_uncaught($exception);
  _crash_session();
  return;
}

# The event of the exception crashed the session (see Sentry::Internal::ReleaseHealth::Session),
# unless there is none yet: it was reported before, or an integration
# captures it as perl unwinds. The process dies of it all the same.
sub _crash_session () {
  my ($session)
    = grep {defined} map { $_->session } Sentry::Scope->get_current_scope,
    Sentry::Scope->get_isolation_scope;
  Sentry::Internal::Client::Cores->current->end_session($session, CRASHED)
    if $session;
  return;
}

# CGI::Carp's die prefixes every line of an exception no eval catches with
# "[<localtime>] <script>: " for the server's error log. The time would make
# the exception's value, and so the issue's title, differ on every event:
# the stamp is removed if each line carries exactly the one CGI::Carp makes.
use constant _LOCALTIME => qr/\w{3} \w{3} [ \d]\d \d\d:\d\d:\d\d \d{4}/;

sub _without_cgi_carp_stamp ($exception) {
  return $exception
    if ref $exception || !$INC{'CGI/Carp.pm'} || !defined &CGI::Carp::stamp;

  # Names the script as when CGI::Carp called it: the outermost caller's file
  my $stamp = CGI::Carp::stamp();
  my $prefix
    = $stamp =~ /\A\[[^\]]*\] (.*)\z/s
    ? qr/\[${\_LOCALTIME}\] \Q$1\E/
    : qr/\Q$stamp\E/;

  my @lines = split /^/m, $exception;
  return $exception if !@lines || any { !/\A$prefix/ } @lines;
  return join '', map {s/\A$prefix//r} @lines;
}

sub _capture_uncaught ($exception) {
  my $integration = Sentry::Scope->get_client->get_integration(__PACKAGE__);
  return
       if !$integration
    || !$integration->capture_uncaught
    || $integration->is_disabled;

  # The request will not finish as its status says, also if the exception
  # was reported before (e.g. by a log message)
  my $request = Sentry::Instrumentation::Web::Request->current;
  $request->fail if $request;

  Sentry::Internal::Unhandled->capture($exception, _UNCAUGHT_MECHANISM,
    reported_anywhere => !!1);
  return;
}

# For integrations that captured an exception and rethrow it, maybe as
# another one (e.g. CGI::Application's "Error executing run mode"): it
# must not be reported again if it ends the program
sub rethrow_reported ($class, $exception) {
  local $Rethrowing_reported = 1;    ## no critic (Variables::ProhibitLocalVars)
  die $exception;
}

# For integrations: $subroutine (its full name) dies with a message made of
# $prefix (a regex) and the exception in $@, adding nothing Sentry should
# group or title by. They release what is linked at the end of their
# outermost unit of work, see Sentry::Internal::Stacktrace::Registry's
# release_wrappings, which drops the links of all integrations.
sub register_rethrowing_sub ($class, $subroutine, $prefix) {
  croak 'register_rethrowing_sub needs a subroutine name and a regex'
    if !defined $subroutine || ref $subroutine || ref $prefix ne 'Regexp';
  $Rethrowing_prefixes{$subroutine} = qr/\A$prefix/;
  return;
}

# A handler installed after ours (e.g. by CGI::Carp's fatalsToBrowser)
# replaces it: puts ours in front again, see Sentry::SDK::Auto
sub to_front ($class) {
  my $current = $SIG{__DIE__};
  return
    if !$Handler || $class->is_disabled || (ref $current && $Ours{$current});

  $Handler = _handler_before($current);
  $SIG{__DIE__} = $Handler;                    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return;
}

# Code that sets a die handler of its own for a while hides ours, e.g.
# Plack::Middleware::StackTrace, which plackup enables in development. Runs
# $code with ours in front of the handler in effect.
sub in_front ($class, $code) {
  my $handler = $class->_handler_in_front // return $code->();
  local $SIG{__DIE__} = $handler;
  return $code->();
}

# For code that cannot be wrapped in a subroutine, e.g. that Mojo::Template
# compiles: the handler to put in effect for a while instead of the
# current one
sub handler_in_front ($class) {
  return $class->_handler_in_front // $SIG{__DIE__};
}

sub _handler_in_front ($class) {
  my $current = $SIG{__DIE__};
  return undef
    if !$Handler || $class->is_disabled || (ref $current && $Ours{$current});
  return _handler_before($current);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::DieHandler - Stack traces and uncaught exceptions

=head1 SYNOPSIS

  # Enabled by default; without capturing uncaught exceptions:
  use Sentry::Integration::DieHandler;

  Sentry::SDK->init({
    integrations =>
      [Sentry::Integration::DieHandler->new(capture_uncaught => 0)],
  });

=head1 DESCRIPTION

Enabled by default. Installs a C<$SIG{__DIE__}> handler in front of the one
in effect at the first C<init>, which is still called. Exceptions pass
through unchanged.

It records where exceptions without a stack trace of their own (strings,
objects of most classes) were thrown, so that capturing them reports that
place (see L<Sentry::SDK/"capture_exception">).

An exception no C<eval> catches ends the program, e.g. a CGI or cron
script, or a server failing to start: it is captured as unhandled, with the
mechanism C<auto.perl.uncaught_exception> and level C<error>, in the scopes
of the place it was thrown. The session of the program or request crashed,
also if the exception was reported before or a framework integration
captures it (see L<Sentry::SDK/"RELEASE HEALTH">). The event is sent before
the process exits (see L<Sentry::SDK/"shutdown_timeout">); the exit status
is the same as without the SDK. A web request it happens in counts as
failed.

=over

=item *

An exception captured before (by the application, or by a framework
integration that rethrows it) is not reported again.

=item *

Mojolicious's die handler, installed before this one, wraps every
string exception in a L<Mojo::Exception>, which adds nothing Sentry should
group by: such an object is reported as the string (type C<Error>, its
message and where it was thrown). A L<Mojo::Exception> the application
throws, and objects other handlers make of strings, keep their class.

=item *

CGI::Application dies with "Error executing class callback in prerun
stage: ..." around the exception of a callback, with the same stack for
every callback: the message is reported as the callback's exception, with
its class and stack, if this handler saw it thrown (see
L</register_rethrowing_sub>). The exception is kept until the outermost
C<new> or C<run> of an application ends; one of a callback run outside of
them (e.g. C<call_hook> called directly) until 20 other string exceptions
have been thrown.

=item *

Compile errors are captured unless an C<eval> loads the code, e.g. a
missing module of a script loaded with L<Sentry::SDK::Auto> or with C<init>
in a C<BEGIN> block. Only the first error counts: the messages perl adds
while it gives up (C<BEGIN failed--compilation aborted>) are not reported
on their own.

=item *

L<CGI::Carp> stamps each line of the message with the time and the
script's name for the server's error log. The exception is reported without
the stamp, which would make every event's title differ; the log still gets
it.

=item *

An exception in an C<END> block is reported with the message perl gives it
(C<END failed--call queue aborted>). Exceptions in C<DESTROY> do not end
the program (perl warns about them) and are not reported.

=item *

Code running with a C<$SIG{__DIE__}> handler of its own (C<local
$SIG{__DIE__}>, or one installed after C<init>) hides this handler: its
exceptions are neither recorded nor reported. L</to_front> puts it in front
again.

=back

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 capture_uncaught

Capture exceptions that end the program. Default: 1. Without, the session
of the program or request still crashes (see L<Sentry::SDK/"RELEASE HEALTH">).

=head1 METHODS

=head2 rethrow_reported

  Sentry::Integration::DieHandler->rethrow_reported($error);

For integrations: dies with C<$error>, an exception they captured already
(or another one standing for it), which is not reported again if it ends
the program.

=head2 register_rethrowing_sub

  Sentry::Integration::DieHandler->register_rethrowing_sub(
    'CGI::Application::call_hook',
    qr/Error executing (?:object|class) callback in \S+ stage: /);

For integrations of the SDK; may change. The subroutine (by its full name)
catches exceptions and dies with a message made of the prefix (a regex,
matched at the start) and the text of the exception it caught (C<die "...:
$@">), adding nothing Sentry should group or title by. Such a message is
reported as that exception, with its type and stack, if this handler saw it
thrown. Such an exception is kept until the integration releases them all,
those of other integrations as well, at the end of its outermost unit of
work (e.g. a request), or until 20 other string exceptions have been
thrown.

=head2 to_front

  Sentry::Integration::DieHandler->to_front;

Puts this handler in front of a C<$SIG{__DIE__}> handler installed after it,
which is still called. L<Sentry::SDK::Auto> does so once the script is
compiled.

=head2 in_front

  Sentry::Integration::DieHandler->in_front(sub { ... });

For integrations: runs the code with this handler in front of a handler the
caller has put in effect, e.g. L<Plack::Middleware::StackTrace>.

=head2 handler_in_front

  local $SIG{__DIE__} = Sentry::Integration::DieHandler->handler_in_front;

For integrations of the SDK; may change. As L</"in_front"> for code that
cannot be wrapped in a subroutine: the handler to put in effect, this one
in front of the current one, or the current one if this one is in effect or
disabled.

=cut
