package Sentry::Integration::DieHandler;
use Sentry::Base 'Sentry::Integration::Base';

use B                            ();
use List::Util                   qw(any);
use Sentry::Scope                ();
use Sentry::Stacktrace           ();
use Sentry::Stacktrace::Registry ();
use Sentry::Util                 qw(signal_handler);
use Sentry::Web::Request         ();

has capture_uncaught => 1;

# Like sentry-python's excepthook integration
use constant _UNCAUGHT_MECHANISM =>
  { type => 'auto.perl.uncaught_exception', handled => 0 };

# Perl's string exceptions, and objects of classes that keep none, carry no
# stack trace. Record it when they are thrown, so that capturing them later
# reports where they were raised. An exception no eval catches ends the
# program: it is captured.
#
# The exception itself is left untouched: code catching it must not notice
# the SDK (`ref $@`, `$@ eq ...`). A handler installed before is called
# afterwards.
my $Handler;    # ours, once installed

# Set while an integration rethrows an exception it reported
our $Rethrowing_reported = 0;    ## no critic (Variables::ProhibitPackageVars)

# The first exception ending the program decides: compiling and END blocks
# die again with messages of their own ("BEGIN failed--compilation aborted")
my $Program_ends = 0;

sub setup_once ($self, $add_global_event_processor) {
  $Handler = _handler_before($SIG{__DIE__});
  $SIG{__DIE__} = $Handler;                         ## no critic (Variables::RequireLocalizedPunctuationVars)
  $self->activate;
  return;
}

# Loads PadWalker now, not at the first die: in the parent of preforked
# workers, before requests
sub setup ($self, $client) {
  $client->local_variables;
  return;
}

sub _handler_before ($previous) {
  return sub {
    my ($exception) = @_;

    # The innermost frame is the die itself
    _on_die($exception, Sentry::Stacktrace->from_caller->caller_frames)
      if defined $exception;

    # perl calls no die handler that is running already, e.g. CGI::Carp's
    # die dying with the message it decorated: neither does this one, or
    # the message would be decorated twice
    my $previous_code = signal_handler($previous) or return;
    return if B::svref_2object($previous_code)->DEPTH;
    return _wrapping_by_mojolicious($previous_code, @_)
      if defined $exception
      && !ref $exception
      && _is_mojolicious($previous_code);
    return $previous_code->(@_);
  };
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

  Sentry::Integration::Base::guarded(sub {
    Sentry::Stacktrace::Registry->record_wrapping($replacement, $exception)
      if ref $replacement eq 'Mojo::Exception'
      && ($replacement->message // '') eq $exception;
  });
  die $replacement;
}

# A failure of the SDK must not replace the exception. perl ends the
# program with $! or $? as exit status, if set.
sub _on_die ($exception, $frames) {
  local ($!, $?);    ## no critic (Variables::RequireInitializationForLocalVars)
  my $ends_program = !$Program_ends && _ends_program();
  Sentry::Integration::Base::guarded(sub {
    $exception = _without_cgi_carp_stamp($exception) if $ends_program;
    my $local_variables = Sentry::Scope->get_client->local_variables;
    Sentry::Stacktrace::Registry->record($exception, $frames,
      $local_variables && sub { $local_variables->capture($frames) });

    # Also when the application rethrows it once more
    Sentry::Stacktrace::Registry->mark_reported($exception)
      if $Rethrowing_reported;

    _capture_uncaught($exception) if $ends_program;
  });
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

# $^S is undef while perl compiles, also inside an eval; then only the
# stack tells. BEGIN blocks look like an eval BLOCK in it.
sub _ends_program () {
  return !$^S if defined $^S;

  my $inner = q{};
  for (my $level = 1; my @frame = caller $level; $level++) {    ## no critic (ControlStructures::ProhibitCStyleForLoops)
    my ($subroutine, $eval_text, $is_require) = @frame[
      Sentry::Stacktrace::CALLER_SUBROUTINE,
      Sentry::Stacktrace::CALLER_EVALTEXT,
      Sentry::Stacktrace::CALLER_IS_REQUIRE
    ];
    return 0
      if $subroutine eq '(eval)'
      && !$is_require
      && (defined $eval_text || $inner !~ /::BEGIN\z/);
    $inner = $subroutine;
  }
  return 1;
}

sub _capture_uncaught ($exception) {
  $Program_ends = 1;

  my $integration = Sentry::Scope->get_client->get_integration(__PACKAGE__);
  return
       if !$integration
    || !$integration->capture_uncaught
    || $integration->is_disabled;

  # The request will not finish as its status says, also if the exception
  # was reported before (e.g. by a log message)
  my $request = Sentry::Web::Request->current;
  $request->fail if $request;

  Sentry::Scope->get_current_scope->capture_exception($exception,
    { mechanism => { _UNCAUGHT_MECHANISM->%* } })
    if !Sentry::Stacktrace::Registry->is_reported($exception);
  return;
}

# For integrations that captured an exception and rethrow it, maybe as
# another one (e.g. CGI::Application's "Error executing run mode"): it
# must not be reported again if it ends the program
sub rethrow_reported ($class, $exception) {
  local $Rethrowing_reported = 1;    ## no critic (Variables::ProhibitLocalVars)
  die $exception;
}

# A handler installed after ours (e.g. by CGI::Carp's fatalsToBrowser)
# replaces it: puts ours in front again, see Sentry::SDK::Auto
sub to_front ($class) {
  my $current = $SIG{__DIE__};
  return
       if !$Handler
    || $class->is_disabled
    || (ref $current && $current == $Handler);

  $Handler = _handler_before($current);
  $SIG{__DIE__} = $Handler;                    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return;
}

# Code that sets a die handler of its own for a while hides ours, e.g.
# Plack::Middleware::StackTrace, which plackup enables in development. Runs
# $code with ours in front of the handler in effect.
sub in_front ($class, $code) {
  my $current = $SIG{__DIE__};
  return $code->()
    if !$Handler
    || $class->is_disabled
    || (ref $current && $current == $Handler);

  local $SIG{__DIE__} = _handler_before($current);
  return $code->();
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::DieHandler - Stack traces and uncaught exceptions

=head1 SYNOPSIS

  # Enabled by default; without capturing uncaught exceptions:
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

An exception no C<eval> catches ends the program, e.g. a CGI or cron script,
or a server failing to start: it is captured as unhandled, with the
mechanism C<auto.perl.uncaught_exception> and level C<error>, like
sentry-python's excepthook integration does, in the scopes of the place it
was thrown. The event is sent before the process exits (see
L<Sentry::SDK/"shutdown_timeout">); the exit status is the same as without
the SDK. A web request it happens in counts as failed.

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

Capture exceptions that end the program. Default: 1.

=head1 METHODS

=head2 rethrow_reported

  Sentry::Integration::DieHandler->rethrow_reported($error);

For integrations: dies with C<$error>, an exception they captured already
(or another one standing for it), which is not reported again if it ends
the program.

=head2 to_front

  Sentry::Integration::DieHandler->to_front;

Puts this handler in front of a C<$SIG{__DIE__}> handler installed after it,
which is still called. L<Sentry::SDK::Auto> does so once the script is
compiled.

=head2 in_front

  Sentry::Integration::DieHandler->in_front(sub { ... });

For integrations: runs the code with this handler in front of a handler the
caller has put in effect, e.g. L<Plack::Middleware::StackTrace>.

=cut
