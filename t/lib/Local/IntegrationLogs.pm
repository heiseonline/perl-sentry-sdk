package Local::IntegrationLogs;
use Sentry::Internal::Base;

use Exporter 'import';
use Sentry::SDK ();

our @EXPORT_OK = qw(integration_logs);

# The Sentry logs a logging integration sent to a Sentry::Transport::Memory,
# flushed first: level, body and the attributes the integration sets
sub integration_logs($transport) {
  Sentry::SDK->flush;
  return [
    map {
      my $attributes = $_->{attributes};
      [
        $_->@{qw(level body)},
        $attributes->{'logger.name'}{value},
        $attributes->{'sentry.origin'}{value},
      ];
    } $transport->logs->@*,
  ];
}

1;
