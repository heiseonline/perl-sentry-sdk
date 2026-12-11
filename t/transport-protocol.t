use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::Delivery;
use Sentry::DSN;
use Sentry::Internal::Transport::Protocol;

describe 'Sentry::Internal::Transport::Protocol' => sub {

  # How the sender process sends like the transport of its worker
  it 'is made again of its config, with other deliveries' => sub {
    my $protocol = Sentry::Internal::Transport::Protocol->new(
      dsn =>
        Sentry::DSN->parse('https://key:secret@sentry.example.com/1')->value,
      sentry_client               => 'sentry.perl/1.0',
      http_timeout                => 5,
      transport_compression_level => 0,
      send_client_reports         => !!0,
      deliveries                  => [Mock::Sentry::Delivery->new],
    );
    my $delivery = Mock::Sentry::Delivery->new;
    my $copy
      = Sentry::Internal::Transport::Protocol->from_config($protocol->config,
        $delivery);

    is_deeply [$copy->config, $copy->deliveries, $copy->url],
      [
        {
          dsn           => 'https://key:secret@sentry.example.com/1',
          sentry_client => 'sentry.perl/1.0',
          http_timeout  => 5,
          transport_compression_level => 0,
          send_client_reports         => !!0,
        },
        [$delivery],
        'https://sentry.example.com/api/1'
      ];
  };
};

runtests;
