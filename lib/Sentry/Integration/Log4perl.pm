package Sentry::Integration::Log4perl;
use Sentry::Base 'Sentry::Integration::Logging';

use Sentry::Integration::Patcher ();
use Sentry::Scope                ();
use Sentry::Severity             ();

# The origin of its Sentry logs
sub origin ($self) {'auto.log.log4perl'}

use constant _SEVERITY => {
  TRACE => Sentry::Severity->Debug,
  DEBUG => Sentry::Severity->Debug,
  INFO  => Sentry::Severity->Info,
  WARN  => Sentry::Severity->Warning,
  ERROR => Sentry::Severity->Error,
  FATAL => Sentry::Severity->Fatal,
};

# Log4perl builds a closure per logger and level that evaluates the message
# (callbacks, filters) once and hands it to the appenders in effect;
# disabled levels get a no-op. The SDK adds itself to the appenders of each
# closure: the application's configuration stays as it is (also when
# Log4perl is initialized again, which drops all appenders), nothing is
# done for disabled levels, and every way of logging (level methods, log,
# logdie, easy mode) passes there.
use constant _NAME => 'Sentry';

sub setup_once ($self, $add_global_event_processor) {
  my $class    = ref $self;
  my $appender = bless { on_log => \&_on_log },
    'Sentry::Integration::Log4perl::Appender';

  Sentry::Integration::Patcher::when_loaded(
    'Log::Log4perl::Logger' => sub {
      return if $self->is_disabled;

      my $problem = $self->incompatibility('Log::Log4perl::Logger');
      return $self->disable($problem) if defined $problem;

      Sentry::Integration::Patcher::around(
        'Log::Log4perl::Logger',
        'generate_coderef',
        sub ($orig, $appenders, @rest) {
          return $orig->([$appenders->@*, [_NAME, $appender]], @rest);
        },
        $class
      );

      # Loggers configured before
      Log::Log4perl::Logger::reset_all_output_methods();
      $self->activate;
    }
  );
  return;
}

# Internals of Log4perl's logger, stable since its first releases
sub incompatibility ($self, $module) {
  return Sentry::Integration::Base::missing_api(
    ['Log::Log4perl::Logger', qw(generate_coderef reset_all_output_methods)]);
}

# What the SDK's appender gets: the category, the level and the evaluated
# message parts
sub _on_log ($category, $level, $parts) {
  my $integration = Sentry::Scope->get_client->get_integration(__PACKAGE__)
    or return;
  my $severity = _SEVERITY->{$level} // _custom_severity($level);
  return
       if !$severity
    || $integration->is_disabled
    || !$integration->wants($severity);

  $parts = [$parts] if ref $parts ne 'ARRAY';
  $integration->record(
    $category, $severity, $parts,
    $Log::Log4perl::JOIN_MSG_ARRAY_CHAR // '',
    _may_die($integration, $severity)
  );
  return;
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
    || !$Log::Log4perl::LOGDIE_MESSAGE_ON_STDERR
    || ( $severity ne Sentry::Severity->Fatal
      && $severity ne Sentry::Severity->Error);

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

# strict, warnings and signatures of Sentry::Base are in effect for the file
package Sentry::Integration::Log4perl::Appender;    ## no critic (Modules::ProhibitMultiplePackages)

# Called as Log4perl calls appenders. Returns false: Log4perl counts the
# appenders that wrote the message, which this one is not.
sub log ($self, $params, $category, $level) {
  Sentry::Integration::Base::guarded(
    sub { $self->{on_log}->($category, $level, $params->{message}) });
  return 0;
}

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

=head1 ATTRIBUTES

See L<Sentry::Integration::Logging/"ATTRIBUTES">.

=head1 METHODS

=head2 origin

The C<sentry.origin> of its Sentry logs, C<auto.log.log4perl>.

=head2 setup_once

See L<Sentry::Integration::Base/"setup_once">.

=head2 incompatibility

See L<Sentry::Integration::Base/"incompatibility">.

=cut
