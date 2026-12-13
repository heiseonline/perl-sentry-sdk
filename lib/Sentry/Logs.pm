package Sentry::Logs;
use Sentry::Internal::Base -base;

use Sentry::LogEntry ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Scope ();

# https://develop.sentry.dev/sdk/telemetry/logs/#logger-module
# One method per level, fire and forget. The scope and the client have
# only the generic capture_log.

sub trace($self, @args) {
  _log(trace => @args);
}
sub debug($self, @args) {
  _log(debug => @args);
}
sub info($self, @args) {
  _log(info => @args);
}
sub warn($self, @args) {
  _log(warn => @args);
}
sub error($self, @args) {
  _log(error => @args);
}
sub fatal($self, @args) {
  _log(fatal => @args);
}

# The parameters of a template are a list, attributes a hash: either may
# be left out. Wrong arguments are reported, logging must not die.
sub _log($level, @args) {
  # Sending a full batch must not change them
  local ($!, $?); ## no critic (Variables::RequireInitializationForLocalVars)
  my $template = shift @args;

  my ($parameters, $given_attributes);
  for my $arg (@args) {
    if (ref $arg eq 'ARRAY') {
      $parameters = $arg;
    } elsif (ref $arg eq 'HASH') {
      $given_attributes = $arg;
    } else {
      logger->warn("Sentry::Logs: ignoring argument '$arg'");
    }
  }

  # Without a template, the client drops it as invalid
  my %attributes = ($given_attributes // {})->%*;
  my $body = $template;
  if (defined $template && $parameters && $parameters->@*) {
    $attributes{"sentry.message.parameter.$_"} = $parameters->[$_]
      for 0 .. $parameters->$#*;
    $attributes{'sentry.message.template'} = $template;
    $body = Sentry::LogEntry->new(
      template => $template,
      parameters => $parameters,
    )->formatted;
  }

  logger->log("[$level] $body", __PACKAGE__) if defined $body;
  Sentry::Scope->get_current_scope->capture_log({
    level => $level,
    body => $body,
    attributes => \%attributes,
  });
  return;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Logs - Sends structured logs to Sentry

=head1 SYNOPSIS

  my $log = Sentry::SDK->logger;

  $log->info('Cache warmed up');
  $log->warn('Order %s of %s failed', [$order_id, $customer_id]);
  $log->error('Payment declined', { 'payment.provider' => 'example' });
  $log->debug('Took %.1f ms', [$elapsed], { 'cache.hit' => \1 });

=head1 DESCRIPTION

Sends L<logs|https://develop.sentry.dev/sdk/telemetry/logs/> to Sentry, which
shows them in its Logs view, linked to the trace (and the span, while one is
active) they were written in. L<Sentry::SDK/"logger"> returns the logger.

Every call sends a log: the call is the decision to send it. To filter or
change logs, use
L<Sentry::SDK/"before_send_log">. What the application logs with
L<Mojo::Log> or L<Log::Log4perl> becomes Sentry logs only if
L<Sentry::SDK/"enable_logs"> names the integration.

Logs are sent in batches, see L<Sentry::SDK/LOGS>. Each has the
L<default attributes|https://develop.sentry.dev/sdk/telemetry/logs/#default-attributes>
C<sentry.sdk.name>, C<sentry.sdk.version>, C<sentry.environment>,
C<sentry.release> (if set), C<sentry.is_localhost> (whether the request
being served came from localhost, see
L<Sentry::Instrumentation::Web::Request/"is_localhost">) and C<server.address> (the
option C<server_name>); C<user.id>, C<user.name> and C<user.email> of the
user the application set (L<Sentry::SDK/"set_user">), as
L<the spec|https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing>
demands whatever L<Sentry::SDK/"send_default_pii"> says; and the
attributes of the scopes in effect (see L<Sentry::SDK/"set_attributes">).
Attributes given with a log take precedence over those of the scopes,
which take precedence over the default ones.

With L<Sentry::SDK/"debug">, logs are printed to STDERR as well.

=head1 METHODS

=head2 trace, debug, info, warn, error, fatal

  $log->info($message);
  $log->info($template, \@parameters);
  $log->info($template, \%attributes);
  $log->info($template, \@parameters, \%attributes);

Sends a log of the level. With parameters, the message is the template
formatted by C<sprintf>, and the template and the parameters are sent as
the attributes C<sentry.message.template> and
C<sentry.message.parameter.0>, C<sentry.message.parameter.1> etc., so that
Sentry can group the logs by template and search them by parameter.

Attributes are strings, numbers, booleans (C<\1> and C<\0>, or JSON
booleans like C<JSON::PP::true>) and lists of one of them, or a hash of
C<value> and C<unit> (see L<Sentry::Unit>); numbers are sent as numbers
unless they were used as strings, other data as text, empty values not at
all. They are sent as given, like the body, the template and its
parameters, as the spec demands for what the application sets
(L<user-set data|https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing>).
Returns nothing.

=head1 SEE ALSO

L<Sentry::SDK/"logger">, L<Sentry::Metrics>

=cut
