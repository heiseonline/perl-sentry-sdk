package Sentry::Integration::Logging;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation qw(guarded);

use Carp ();
use List::Util qw(any);
use Scalar::Util qw(blessed);
use Sentry::Internal::CallContext ();
use Sentry::Internal::Exception ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Scope ();
use Sentry::Severity ();
use Sentry::Internal::Severity ();
use Sentry::Internal::ReportedExceptions ();
use Sentry::Internal::Stacktrace::Registry ();

has level => (default => Sentry::Severity::INFO);
# Messages are breadcrumbs, errors reach Sentry as the exceptions the die
# handler and the frameworks capture
has 'event_level';
# Sentry logs from this severity on, with the option enable_logs
has logs_level => (default => Sentry::Severity::INFO);

# Whether enable_logs of the client names it, asked for each message logged
has _logs_enabled => (is => 'rw', default => false);

# Logger name patterns => regex, for all logging integrations
my %Ignored;

# Set while a message is recorded: whatever the SDK logs meanwhile (e.g. a
# before_send logging through the application's logger) is not recorded
our $Recording = false; ## no critic (Variables::ProhibitPackageVars)

sub ignore_logger($class, $pattern) {
  my $regex = join '.*', map { quotemeta } split /\*/, $pattern, -1;
  $Ignored{$pattern} = qr/\A$regex\z/;
  return;
}

sub unignore_logger($class, $pattern) {
  delete $Ignored{$pattern};
  return;
}

# A misspelt threshold (e.g. Mojo::Log's "warn") would silently record
# nothing
sub new($class, @args) {
  my $self = $class->SUPER::new(@args);
  for my $option (qw(level event_level logs_level)) {
    my $threshold = $self->$option;
    next
      if !defined $threshold || Sentry::Internal::Severity->parse($threshold);
    my @severities = map { $_->value } Sentry::Internal::Severity->all;
    logger->warn(
      qq{$class: $option "$threshold" is no severity (@severities), recording none},
    );
  }
  return $self;
}

# Spec: telemetry/logs/#auto-emitted-logs (an opt-in per integration). A
# subclass is named like the integration it is based on, an application's
# own integration by its class.
sub setup($self, $client) {
  $self->_logs_enabled(
    any {
      $self->isa(/::/ ? $_ : "Sentry::Integration::$_")
    } $client->get_options->enable_logs->@*,
  );
  return;
}

# Whether a message of $severity would be recorded: logging integrations
# ask before they do any work for a message
sub wants($self, $severity) {
  $severity = Sentry::Internal::Severity->parse($severity) // return false;
  return !!(_reaches($severity, $self->event_level) ||
    ($self->breadcrumbs && _reaches($severity, $self->level)) ||
    $self->_sends_log($severity));
}

# What the application logs becomes Sentry logs only if it opted in: they
# count against a quota. Spec: telemetry/logs/#auto-emitted-logs
sub _sends_log($self, $severity) {
  return !!($self->_logs_enabled && _reaches($severity, $self->logs_level));
}

# Unknown thresholds, like undef, are never reached
sub _reaches($severity, $threshold) {
  $threshold = Sentry::Internal::Severity->parse($threshold) // return false;
  return $severity->reaches($threshold);
}

use constant _RECORD_OPTIONS => {
  breadcrumb_only => true,
  stack => true,
  context => true,
};

# Records a message the application's logger wrote: an event from
# event_level on, then a breadcrumb from level on.
# $parts are what the application passed the logger, which joins them with
# $separator. %options: breadcrumb_only, the logger dies right after the
# message, and that exception is the event; stack, the lines of a stack
# trace the logger wrote with the message; context, of the call (see
# Sentry::Integration::Base/patch), resolved now if not given.
sub record($self, $logger, $severity, $parts, $separator, %options) {
  my @unknown = sort grep { !_RECORD_OPTIONS->{$_} } keys %options;
  Carp::croak "Unknown options of record: @unknown" if @unknown;

  return if $Recording;
  $severity = Sentry::Internal::Severity->parse($severity) // return;
  return if any { $logger =~ $_ } values %Ignored;

  # Capturing must not change what the application checks after logging,
  # e.g. `open ... or do { $log->error(...); die "...: $!" }`
  local ($!, $?); ## no critic (Variables::RequireInitializationForLocalVars)
  # local, not a guard of Sentry::Internal::Reentrancy: once per message
  local $Recording = true; ## no critic (Variables::ProhibitLocalVars)
  guarded(sub {
    my $instrumentation = $self->instrumentation(
      $options{context} // Sentry::Internal::CallContext->current,
    );
    my $message = _without_trailing_newlines(
      join $separator, map { $_ // '' } $parts->@*,
    );
    # A copy each below: hooks may change one (before_send ...)
    my $stack = $options{stack};
    $self->_capture(
      $instrumentation,
      $logger,
      $severity,
      $message,
      $parts,
      $stack,
    ) if !$options{breadcrumb_only} && _reaches($severity, $self->event_level);
    $instrumentation->add_breadcrumb({
      type => 'log',
      level => $severity->value,
      category => $logger,
      message => $message,
      $stack ? (data => { stack => [$stack->@*] }) : (),
    }) if $self->breadcrumbs && _reaches($severity, $self->level);
    $self->_send_log(
      $instrumentation->scrubber,
      $logger,
      $severity,
      $message,
      $stack,
    ) if $self->_sends_log($severity);
  });
  return;
}

# https://develop.sentry.dev/sdk/telemetry/logs/#default-attributes. What
# the application logged is collected: scrubbed like the message of events.
sub _send_log($self, $scrubber, $logger, $severity, $message, $stack) {
  Sentry::Scope->get_current_scope->capture_log({
    level => $severity->log_level,
    body => $scrubber->text($message),
    attributes => {
      $stack
        ? ('code.stacktrace' => $scrubber->text(join "\n", $stack->@*))
        : (),
      'logger.name' => $logger,
      'sentry.origin' => $self->origin,
    },
  });
  return;
}

sub _without_trailing_newlines($message) {
  return ($message // '') =~ s/\n+\z//r;
}

# A message carrying an exception is reported as that exception, unless it
# has been captured already (e.g. by a framework integration, which logs
# it, too)
sub _capture(
  $self,
  $instrumentation,
  $logger,
  $severity,
  $message,
  $parts,
  $stack,
) {
  my ($exception, $reported) = _carried_exception($parts);
  return if $reported;

  my $event = defined $exception
    ? $instrumentation
      ->context
      ->core
      ->event_from_exception($exception, {
        mechanism => { type => $self->origin, handled => true },
      })
    : {};
  Sentry::Internal::ReportedExceptions->mark(
    $exception,
    Sentry::Scope->get_isolation_scope,
  ) if defined $exception;

  my $scrubber = $instrumentation->scrubber;
  Sentry::Scope->get_current_scope->capture_event_by(
    $instrumentation->context->client,
    {
      $event->%*,
      level => $severity->value,
      logger => $logger,
      logentry => { message => $scrubber->text($message) },
      $stack
        ? (extra => { stack => [map { $scrubber->text($_) } $stack->@*] })
        : (),
    },
    { defined $exception ? (original_exception => $exception) : () },
  );
  return;
}

# The exception among the parts of a message, and whether it was reported:
# an object with a stack trace or one thrown recently, or a string ending
# with the message of an exception thrown recently ("Failed: $@"). Other
# objects (e.g. a response logged with its error) are no exceptions.
sub _carried_exception($parts) {
  for my $part (grep { defined } $parts->@*) {
    if (!ref $part) {
      my $thrown =
        Sentry::Internal::Stacktrace::Registry->message_ending($part) // next;
      return (
        $thrown,
        Sentry::Internal::ReportedExceptions->was_captured($thrown),
      );
    }
    if (!blessed $part) {
      next if !Sentry::Internal::Stacktrace::Registry->knows($part);
      return ($part, Sentry::Internal::ReportedExceptions->was_captured($part));
    }

    # Mojolicious logs a string exception it caught wrapped in a new
    # Mojo::Exception
    my $text = $part->can('message') && $part->message;
    return ($part, 1)
      if Sentry::Internal::ReportedExceptions->was_captured($part) ||
        (defined $text &&
          !ref $text &&
          Sentry::Internal::ReportedExceptions->was_captured($text));
    return ($part, 0)
      if Sentry::Internal::Stacktrace::Registry->knows($part) ||
        Sentry::Internal::Exception->new(thrown => $part)->caller_frames;
  }
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Logging - Base class of the logging integrations

=head1 SYNOPSIS

  use Sentry::Integration::Log4perl;
  use Sentry::Integration::MojoLog;

  # Breadcrumbs from warn on, events from fatal on
  Sentry::SDK->init({
    integrations => [
      Sentry::Integration::MojoLog->new(
        level => 'warning',
        event_level => 'fatal',
      ),
      Sentry::Integration::Log4perl->new(event_level => 'error'),
    ],
  });

  # Nothing of these loggers
  Sentry::Integration::Logging->ignore_logger('My::Noisy::*');

=head1 DESCRIPTION

The logging integrations (L<Sentry::Integration::MojoLog>,
L<Sentry::Integration::Log4perl>) record what the application logs:
messages from L</"level"> on as breadcrumbs (type C<log>, category the
logger's name), messages from L</"event_level"> on as events (C<logger> and
C<logentry> set), and, if L<Sentry::SDK/"enable_logs"> names the
integration (C<Log4perl>, C<MojoLog>), messages from L</"logs_level"> on
as Sentry logs (see L<SDK
integrations|https://develop.sentry.dev/sdk/telemetry/logs/#sdk-integrations>).
The event of a message comes before its breadcrumb, so it does not contain
it.

Only messages at a level the logger's configuration enables are recorded;
thresholds and filters of single outputs (e.g. Log4perl appenders) are not
taken into account. What the logger writes, C<$!> and C<$?> stay as they
are.

Sentry groups the events by their message, which is the text as logged:
messages with variable parts (ids, names) open an issue each.
L<Mojo::Log> and L<Log::Log4perl> get the finished text only, no template
and arguments. Log stable
text, put the variable parts into an exception, tags or the scope, or
capture the message with a template and parameters (see
L<Sentry::SDK/"capture_message">).

A message carrying an exception is reported as that exception (mechanism
the integration's origin, e.g. C<auto.log.log4perl>, see
L<errors|https://develop.sentry.dev/sdk/telemetry/errors/#exception-mechanism>),
with the message as C<logentry>: an exception object passed to the logger,
or text ending with the message of an exception thrown recently, e.g. C<<
$log->error("Request failed: $@") >>. If that exception was captured
already, e.g. by L<Mojolicious::Plugin::SentrySDK>, which Mojolicious logs
as well, the message is no event of its own, only a breadcrumb; an
exception reported by a log message is not reported again when it ends the
program. Text carries an exception if it is or ends with the message of
one, and that message names the place perl added (C<at FILE line N.>);
messages ending with a newline count only as they are, so that C<"connect
timeout\n"> is not taken for a C<"timeout\n"> thrown before.

Logging and dying in one (Log4perl's C<logdie>, C<logcroak>,
C<logconfess>, C<error_die>) records the message as breadcrumb only, also
from L</"event_level"> on: the exception is the event, captured once by
L<Sentry::Integration::DieHandler> or the framework integration if no
C<eval> catches it. Not so for C<LOGDIE> of Log4perl's easy mode, which
cannot be told apart from C<FATAL>, nor with C<:no_extra_logdie_message>,
which makes C<logdie> exit instead of die.

Logging with a stack trace (Log4perl's C<logconfess>, C<logcroak>,
C<logcluck>, C<logcarp>) records one message per call, the frames of the
stack trace as C<stack>, a list of lines, in the breadcrumb's C<data> and
the event's C<extra>, and as C<code.stacktrace> (the OpenTelemetry
attribute, one text) in the attributes of the Sentry log.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">, and:

=head2 level

The severity (C<debug>, C<info>, C<warning>, C<error>, C<fatal>) from which
on messages become breadcrumbs. Default: C<info>. undef records none.

=head2 event_level

The severity from which on messages become events. Default: undef, none:
errors reach Sentry as the exceptions the die
handler and the framework integrations capture, log messages are the
breadcrumbs leading to them. Set it to C<error> to send logged errors as
well.

=head2 logs_level

The severity from which on messages are sent as Sentry logs (see
L<Sentry::SDK/LOGS>) if the option L<Sentry::SDK/"enable_logs"> names the
integration, default C<info>. undef sends none. The logs have the level of the message (C<warn>
for C<warning>), the message as body and the attributes C<logger.name> (the
category of the breadcrumbs) and C<sentry.origin> (the integration's
L<Sentry::Integration::Base/"origin">).

=head1 METHODS

=head2 new

  my $integration = Sentry::Integration::MojoLog->new(level => 'warning');

Takes the attributes above. A threshold that is no severity is reported
with a warning and records nothing.

=head2 ignore_logger

  Sentry::Integration::Logging->ignore_logger('My::Noisy');
  Sentry::Integration::Logging->ignore_logger('My::Noisy::*');

Records no messages of loggers with this name, for all logging
integrations; C<*> matches any text. Names are those of the breadcrumbs'
category.

=head2 unignore_logger

  Sentry::Integration::Logging->unignore_logger('My::Noisy');

Undoes L</"ignore_logger"> of the same pattern.

=head2 setup

Takes from L<Sentry::SDK/"enable_logs"> of the client whether it names
the integration, see L<Sentry::Integration::Base/"setup">. A subclass of
L<Sentry::Integration::Log4perl> or L<Sentry::Integration::MojoLog> is
named like the integration it is based on; an own integration built on
this class by its class name (C<< enable_logs => ['My::App::Logging'] >>),
which must then be configured in L<Sentry::SDK/"integrations">.

=head2 wants

  return $orig->(@args) if !$integration->wants('debug');

For logging integrations: whether a message of the severity would be
recorded, to do no work for others.

=head2 record

  $integration->record(
    $logger_name,
    $severity,
    \@parts,
    $separator,
    breadcrumb_only => 1,
    stack => \@lines,
  );

For logging integrations: records a message the logger wrote. C<@parts>
are what the application passed the logger, which joins them with
C<$separator>. Options: C<breadcrumb_only>, the logger dies after the
message, it is no event; C<stack>, the lines of a stack trace the logger
wrote with the message, as C<stack> in the breadcrumb's C<data> and the
event's C<extra>, as C<code.stacktrace> in the attributes of the Sentry
log; C<context>, the C<$context> of a wrapper of
L<Sentry::Integration::Base/"patch">, else the call in effect is resolved.
Dies on unknown options; failures recording are logged, never thrown.

=cut
