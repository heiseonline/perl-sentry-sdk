use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Instrumentation::Web::CGIHeader;

# What each part left the header as, whether its end was seen, its status
sub read_header(@parts) {
  my $header = Sentry::Instrumentation::Web::CGIHeader->new;
  return [
    [map { $header->add_output($_) ? 'complete' : 'reading' } @parts],
    $header->ended ? 'ended' : 'no end',
    $header->http_status,
  ];
}

describe 'Sentry::Instrumentation::Web::CGIHeader' => sub {
  it 'reads the Status header, also printed in parts' => sub {
    is_deeply
      read_header(
        "Content-Type: text/html\r\nSta",
        "tus: 404 Not Found\r\n\r\n",
        'body',
      ),
      [[qw(reading complete complete)], 'ended', 404];
  };

  it 'reads the status line of non-parsed headers' => sub {
    is_deeply read_header("HTTP/1.1 503 Busy\nContent-Type: text/plain\n\n"), [
      ['complete'],
      'ended',
      503,
    ];
  };

  it 'tells redirects to other sites from those inside the server' => sub {
    is_deeply
      [
        read_header("Location: https://example.com/\n\n"),
        read_header("Location: /elsewhere\n\n"),
      ],
      [[['complete'], 'ended', 302], [['complete'], 'ended', undef]];
  };

  it 'defaults to 200' => sub {
    is_deeply read_header("Content-Type: text/plain\n\nok"), [
      ['complete'],
      'ended',
      200,
    ];
  };

  it 'gives up on output that is no header' => sub {
    is_deeply read_header('x' x 8_192, 'x'), [
      [qw(reading complete)],
      'no end',
      undef,
    ];
  };
};

runtests;
