package Sentry::Integration::MojoLog;
use Sentry::Internal::Base 'Sentry::Integration::Logging';

use Sentry::Instrumentation::Patcher ();
use Sentry::Internal::Severity       ();

# The origin of its Sentry logs
sub origin ($self) {'auto.log.mojo_log'}

use constant _SEVERITY => {
  trace => Sentry::Internal::Severity::DEBUG,
  debug => Sentry::Internal::Severity::DEBUG,
  info  => Sentry::Internal::Severity::INFO,
  warn  => Sentry::Internal::Severity::WARNING,
  error => Sentry::Internal::Severity::ERROR,
  fatal => Sentry::Internal::Severity::FATAL,
};

# The level methods are Mojo::Log's documented API in all versions; the
# message event is not: applications replace its subscribers to change
# the output, and Mojolicious 8.0 emits it for every level
sub install ($self) {
  $self->_patch_level($_) for qw(debug info warn error fatal);

  # Since Mojolicious 9.0
  Sentry::Instrumentation::Patcher::when_loaded('Mojo::Log' =>
      sub { $self->_patch_level('trace') if Mojo::Log->can('trace') });
  return;
}

sub _patch_level ($self, $mojo_level) {
  my $severity = _SEVERITY->{$mojo_level};

  $self->patch(
    'Mojo::Log',
    'Mojo::Log',
    $mojo_level,
    sub ($integration, $context, $orig, $log, @args) {
      return $orig->($log, @args) if !$integration->wants($severity);

      # A callback (Mojolicious 8.17 and newer) is called by Mojo::Log, and
      # only if the message is logged, which this one notes
      my ($lazy, $logged, @parts);
      if (@args && ref $args[0] eq 'CODE') {
        my $callback = shift @args;
        $lazy = sub (@callback_args) {
          $logged = 1;
          return @parts = $callback->(@callback_args);
        };
      } else {
        @parts = @args;
      }

      my $result = $orig->($log, $lazy // (), @args);
      # Joined as Mojolicious 9 does
      $integration->record(_caller_package(), $severity, \@parts, ' ',
        context => $context)
        if $lazy ? $logged : $log->is_level($mojo_level);
      return $result;
    }
  );
  return;
}

# Mojo::Log has no names: the package logging is the logger, as the
# category of Log::Log4perl's get_logger() is
sub _caller_package () {
  my $level = 1;
  my ($package, $file);
  do { ($package, $file) = caller $level++ }
    while defined $package
    && ($package =~ /\ASentry::Integration::/
      || Sentry::Instrumentation::Patcher::is_wrapper_file($file));
  return $package // 'main';
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::MojoLog - Breadcrumbs and events from Mojo::Log

=head1 DESCRIPTION

Enabled by default. Records what is logged with L<Mojo::Log>, e.g. by
C<< $app->log >> and C<< $c->log >> of a Mojolicious application, as
breadcrumbs and events, see L<Sentry::Integration::Logging>. Levels map to
Sentry's severities: C<trace> and C<debug> to C<debug>, C<warn> to
C<warning>, the others to the same name.

Mojo::Log has no logger names: the category is the package logging the
message, e.g. C<My::App::Controller::Orders>, or
L<Mojolicious::Plugin::DefaultHelpers> for what Mojolicious logs itself.
The message is the parts joined with a space, as Mojolicious 9
does (8 puts them on lines of their own), without the context of
L<Mojo::Log/"context"> (e.g. the request id). Exceptions of requests,
which L<Mojolicious::Plugin::SentrySDK> captures and Mojolicious logs, are
no second event.

Subclasses overriding the level methods (e.g. L<MojoX::Log::Log4perl>,
which logs through L<Log::Log4perl> and so through
L<Sentry::Integration::Log4perl>) are not recorded here.

=head1 ATTRIBUTES

See L<Sentry::Integration::Logging/"ATTRIBUTES">.

=head1 METHODS

=head2 origin

The C<sentry.origin> of its Sentry logs, C<auto.log.mojo_log>.

=head2 install

See L<Sentry::Integration::Base/"install">.

=cut
