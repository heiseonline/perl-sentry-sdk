package Sentry::Integration::Log4perl;
use Sentry::Internal::Base 'Sentry::Integration::Logging';

use Sentry::Instrumentation ();

use Sentry::Internal::Integration::Log4perl::TracingCall ();
use Sentry::Instrumentation::Patcher                     ();
use Sentry::Internal::CallContext                        ();
use Sentry::Internal::Phases                             ();
use Sentry::Internal::Severity                           ();

# The origin of its Sentry logs
sub origin ($self) {'auto.log.log4perl'}

use constant _SEVERITY => {
  TRACE => Sentry::Internal::Severity::DEBUG,
  DEBUG => Sentry::Internal::Severity::DEBUG,
  INFO  => Sentry::Internal::Severity::INFO,
  WARN  => Sentry::Internal::Severity::WARNING,
  ERROR => Sentry::Internal::Severity::ERROR,
  FATAL => Sentry::Internal::Severity::FATAL,
};

# Log4perl builds a closure per logger and level that evaluates the message
# (callbacks, filters) once and hands it to the appenders in effect;
# disabled levels get a no-op. The SDK adds itself to the appenders of each
# closure: the application's configuration stays as it is (also when
# Log4perl is initialized again, which drops all appenders), nothing is
# done for disabled levels, and every way of logging (level methods, log,
# logdie, easy mode) passes there.
use constant _NAME => 'Sentry';

# These methods log the message with the stack trace Carp adds a line at a
# time, at the level given, then warn or die with it by the function named.
# The lines of a call are one message, recorded before that function runs:
# the die handler captures an exception no eval catches right away.
use constant _TRACING_CALLS => {
  logcarp    => [WARN  => 'Carp::carp'],
  logcluck   => [WARN  => 'Carp::cluck'],
  logcroak   => [FATAL => 'Carp::croak'],
  logconfess => [FATAL => 'Log::Log4perl::Logger::confess']
  ,    # imported from Carp
};

sub setup_once ($self) {
  my $class    = ref $self;
  my $appender = bless { on_log => \&_on_log },
    'Sentry::Integration::Log4perl::Appender';

  Sentry::Instrumentation::Patcher::when_loaded(
    'Log::Log4perl::Logger' => sub {
      return if $self->is_disabled;

      my $problem = $self->incompatibility('Log::Log4perl::Logger');
      return $self->disable($problem) if defined $problem;

      # Also without a client: loggers configured before init get the
      # appender, which checks for one per message. Not by patch, which
      # passes calls without a client on.
      my $phases = Sentry::Internal::Phases->new(
        $class,
        "$class Log::Log4perl::Logger::generate_coderef",
        {
          arguments => sub ($integration, $context, $, $appenders, @rest) {
            return ([$appenders->@*, [_NAME, $appender]], @rest);
          }
        }
      );
      Sentry::Instrumentation::Patcher::around(
        'Log::Log4perl::Logger', 'generate_coderef',
        $phases->wrapper($self), $class
      );

      # Escape hatch from phases: frame-exact (caller_depth counts the
      # wrapper's frames) and a glob localized for the call
      for my $method (sort keys _TRACING_CALLS->%*) {
        Sentry::Instrumentation::Patcher::around('Log::Log4perl::Logger',
          $method, _collecting_lines(_TRACING_CALLS->{$method}->@*), $class);
      }

      # Loggers configured before
      Log::Log4perl::Logger::reset_all_output_methods();
      $self->activate;
    }
  );
  return;
}

# Internals of Log4perl's logger, stable since its first releases. The
# functions the tracing methods hand over to are not checked: without them,
# their lines are recorded only when the call ends.
sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api([
    'Log::Log4perl::Logger',
    qw(generate_coderef reset_all_output_methods),
    keys _TRACING_CALLS->%*
  ]);
}

# The tracing call running, if any
our $Tracing_call;    ## no critic (Variables::ProhibitPackageVars)

# Carp's stack trace leaves out the wrapper's frame
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

sub _collecting_lines ($level, $hand_over_name) {
  my $glob = do {
    no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
    \*{$hand_over_name};
  };
  my $hand_over = *{$glob}{CODE};

  # In place of the function during a call. Without a closure per call: a
  # module imported meanwhile (`use Carp`) keeps it. By goto: Carp names
  # the place as without the SDK.
  my $closing = sub {
    $Tracing_call->close
      if $Tracing_call && caller eq 'Log::Log4perl::Logger';
    goto &$hand_over;
  };

  return sub ($orig, $logger, @args) {

    # Log4perl's layouts (%F, %L, %M) name the caller_depth-th frame above
    # the method: the wrapper's frames count, too
    my $frames = 1;
    $frames++
      while Sentry::Instrumentation::Patcher::is_wrapper_file(
        (caller($frames - 1))[1] // '');
    ## no critic (Variables::ProhibitLocalVars)
    local $Log::Log4perl::caller_depth
      = $Log::Log4perl::caller_depth + $frames;

    # Recorded at the latest when the call ends, e.g. by exit
    local $Tracing_call
      = Sentry::Internal::Integration::Log4perl::TracingCall->new(\&_record,
        $logger->{category}, $level);

    # Perl 5.34 warns of a redefined sub, though the glob is localized
    no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
    local *$glob = $closing;
    return $orig->($logger, @args);
  };
}

# What the SDK's appender gets: the category, the level and the evaluated
# message parts
sub _on_log ($category, $level, $parts) {
  $parts = [$parts] if ref $parts ne 'ARRAY';
  return if $Tracing_call && $Tracing_call->take($category, $level, $parts);
  _record($category, $level, $parts);
  return;
}

sub _record ($category, $level, $parts, $stack = undef) {
  my $context     = Sentry::Internal::CallContext->current;
  my $integration = $context->integration(__PACKAGE__) or return;
  my $severity    = _SEVERITY->{$level} // _custom_severity($level);
  return
       if !$severity
    || $integration->is_disabled
    || !$integration->wants($severity);

  $integration->record(
    $category, $severity, $parts, $Log::Log4perl::JOIN_MSG_ARRAY_CHAR // '',
    breadcrumb_only => _may_die($integration, $severity),
    context         => $context,
    $stack ? (stack => $stack) : ()
  );
  return;
}

# https://develop.sentry.dev/sdk/foundations/client/configuration/#log-context:
# the values of the Log4perl MDC that context_tags names, on errors and
# messages. The context of the log line, more specific than the scopes:
# its values win over their tags.
sub process_event ($self, $event, $hint, $client) {
  return $event if defined $event->{type} || !$INC{'Log/Log4perl/MDC.pm'};
  my %tags;
  for my $key ($client->get_options->context_tags->@*) {
    my $value = Log::Log4perl::MDC->get($key);
    $tags{$key} = "$value" if defined $value && !ref $value;
  }
  $event->{tags} = { ($event->{tags} // {})->%*, %tags } if %tags;
  return $event;
}

# logdie and its kin die right after logging: the exception is captured
# once, by the die handler or a framework, so the message is no event of
# its own. Detected by the stack, as a wrapper would add frames to the
# caller_depth Log4perl's layouts (%F, %L) count on.
use constant _CALLER_SUB => 3;    # of caller's list
use constant _DYING_CALLS => qr/
  \ALog::Log4perl::Logger::(?:logdie|logcroak|logconfess|error_die)\z
/x;

# The dying calls log at fatal or error; the stack is walked only for a
# message that would be an event
sub _may_die ($integration, $severity) {
  return 0 if !defined $integration->event_level

    # :no_extra_logdie_message: logdie exits instead, nothing else reports
    || !$Log::Log4perl::LOGDIE_MESSAGE_ON_STDERR || !$severity->is_error;

  my $depth = 1;
  while (my $sub = (caller $depth++)[_CALLER_SUB]) {
    return 1 if $sub =~ _DYING_CALLS;
  }
  return 0;
}

# Levels of Log::Log4perl::Logger::create_custom_level (e.g. NOTICE between
# INFO and WARN) count as the standard level below them
sub _custom_severity ($level) {
  my $priority = Log::Log4perl::Level::to_priority($level);
  my ($standard)
    = grep { Log::Log4perl::Level::to_priority($_) <= $priority }
    qw(FATAL ERROR WARN INFO DEBUG TRACE);
  return $standard && _SEVERITY->{$standard};
}

# strict, warnings and signatures of Sentry::Internal::Base are in effect for the file
package Sentry::Integration::Log4perl::Appender;    ## no critic (Modules::ProhibitMultiplePackages)

# Called as Log4perl calls appenders. Returns false: Log4perl counts the
# appenders that wrote the message, which this one is not.
sub log ($self, $params, $category, $level) {
  Sentry::Instrumentation::guarded(
    sub { $self->{on_log}->($category, $level, $params->{message}) });
  return 0;
}

Sentry::Internal::Base::clean_namespace('Sentry::Integration::Log4perl');

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Log4perl - Breadcrumbs and events from Log::Log4perl

=head1 DESCRIPTION

Enabled by default. Records what is logged with L<Log::Log4perl> as
breadcrumbs and events, see L<Sentry::Integration::Logging>, with the
application's configuration as it is: messages count at the levels a
logger's configuration enables, if it has an appender at all. The
category is the logger's (e.g. C<My.App.Orders>), the message is joined as
Log4perl joins it. Levels map to Sentry's severities: C<TRACE> and
C<DEBUG> to C<debug>, C<WARN> to C<warning>, the others to the same name;
custom levels to the one of the standard level below them.

C<logconfess>, C<logcroak>, C<logcluck> and C<logcarp> (and C<LOGCONFESS>
and its kin of easy mode) log a line at a time: the lines of a call are
recorded as one message, the lines Carp indents (the frames of the stack
trace) as C<stack> (see L<Sentry::Integration::Logging/"DESCRIPTION">).
It is recorded before the call dies or warns, so that the event of an
exception no C<eval> catches contains its breadcrumb; when the call exits
instead (C<:no_extra_logdie_message>), as it ends. What a die or warn
handler logs meanwhile is a message of its own.

The values of the L<Log::Log4perl::MDC> that L<Sentry::SDK/context_tags>
names become tags of errors and messages, also of those not logged, over
tags of the same name of the scopes.

=head1 ATTRIBUTES

See L<Sentry::Integration::Logging/"ATTRIBUTES">.

=head1 METHODS

=head2 origin

The C<sentry.origin> of its Sentry logs, C<auto.log.log4perl>.

=head2 setup_once

See L<Sentry::Integration::Base/"setup_once">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=head2 process_event

Tags errors and messages with the values of the
L<Log::Log4perl::MDC> that L<Sentry::SDK/context_tags> names.
See L<Sentry::Integration::Base/"process_event">.

=cut
