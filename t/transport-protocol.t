use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::Delivery;
use Sentry::DSN;
use Sentry::Internal::Transport::Protocol;
use Sentry::Options;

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

  # The sender process takes them from its worker's config
  it 'validates the options it takes as Sentry::Options does' => sub {
    my %config = (
      dsn                         => 'https://key@sentry.example.com/1',
      sentry_client               => 'sentry.perl/1.0',
      http_timeout                => 0,
      transport_compression_level => 10,
      send_client_reports         => 'maybe',
    );
    my $error = dies {
      Sentry::Internal::Transport::Protocol->from_config(\%config)
    };

    is_deeply [
      [
        map {
          Sentry::Internal::Transport::Protocol->validator($_)
            == Sentry::Options->declaration($_)->validator
        } Sentry::Internal::Transport::Protocol::OPTIONS
      ],
      $error
        =~ /\A\QSentry::Internal::Transport::Protocol: invalid argument http_timeout, '0': not a positive number\E/
      ],
      [[(!!1) x 3], !!1];
  };
};

runtests;
