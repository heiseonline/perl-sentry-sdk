use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Sentry::DataScrubber;
use Test::Spec;

describe 'Sentry::DataScrubber' => sub {
  my $scrubber;
  my $pii_scrubber;

  before each => sub {
    $scrubber     = Sentry::DataScrubber->new;
    $pii_scrubber = Sentry::DataScrubber->new(send_default_pii => 1);
  };

  describe 'headers()' => sub {
    my %headers = (
      'Content-Type'        => 'text/html',
      'authorization'       => 'Bearer abc',
      'COOKIE'              => 'session=abc',
      'X-Api-Key'           => 'abc',
      'X-Forwarded-For'     => '192.0.2.1',
      'HTTP_AUTHORIZATION'  => 'Basic abc',
      'HTTP_COOKIE'         => 'session=abc',
      'HTTP_X_CSRF_TOKEN'   => 'abc',
      'HTTP_ACCEPT'         => 'text/html',
      'Proxy-Authorization' => 'Basic abc',
    );

    it 'filters credentials and personal data case-insensitively' => sub {
      is_deeply $scrubber->headers(\%headers),
        {
          'Content-Type'        => 'text/html',
          'authorization'       => '[Filtered]',
          'COOKIE'              => '[Filtered]',
          'X-Api-Key'           => '[Filtered]',
          'X-Forwarded-For'     => '[Filtered]',
          'HTTP_AUTHORIZATION'  => '[Filtered]',
          'HTTP_COOKIE'         => '[Filtered]',
          'HTTP_X_CSRF_TOKEN'   => '[Filtered]',
          'HTTP_ACCEPT'         => 'text/html',
          'Proxy-Authorization' => '[Filtered]',
        };
    };

    it 'keeps personal data but filters credentials with send_default_pii' =>
      sub {
        is_deeply $pii_scrubber->headers(\%headers),
        {
          %headers,
          'authorization'       => '[Filtered]',
          'X-Api-Key'           => '[Filtered]',
          'HTTP_AUTHORIZATION'  => '[Filtered]',
          'HTTP_X_CSRF_TOKEN'   => '[Filtered]',
          'Proxy-Authorization' => '[Filtered]',
        };
      };
  };

  it 'cookies() only with send_default_pii' => sub {
    is_deeply [
      $scrubber->cookies({ lang => 'de' }),
      $pii_scrubber->cookies({ lang => 'de', session_id => 'abc' })
      ],
      [undef, { lang => 'de', session_id => '[Filtered]' }];
  };

  it 'env() uses an allowlist' => sub {
    my %env = (
      SERVER_NAME => 'example.com',
      SERVER_PORT => 443,
      REMOTE_ADDR => '192.0.2.1',
      DB_PASSWORD => 'secret',
      PATH        => '/bin',
    );

    is_deeply [$scrubber->env(\%env), $pii_scrubber->env(\%env)],
      [
        { SERVER_NAME => 'example.com', SERVER_PORT => 443 },
        {
          SERVER_NAME => 'example.com',
          SERVER_PORT => 443,
          REMOTE_ADDR => '192.0.2.1'
        }
      ];
  };

  it 'params() filters sensitive keys recursively' => sub {
    is_deeply $scrubber->params({
      user     => 'jane',
      Password => 'secret',
      nested   => [{ api_key => 'abc', page => 2 }],
      }),
      {
        user     => 'jane',
        Password => '[Filtered]',
        nested   => [{ api_key => '[Filtered]', page => 2 }],
      };
  };

  describe 'body()' => sub {
    my %body = (text => 'x' x 2_000, password => 'secret');

    it 'scrubs and limits the size' => sub {
      is_deeply [
        Sentry::DataScrubber->new(max_request_body_size => 'medium')
          ->body(\%body),
        Sentry::DataScrubber->new(max_request_body_size => 'small')
          ->body(\%body),
        Sentry::DataScrubber->new(max_request_body_size => 'never')
          ->body({ a => 1 }),
        $scrubber->body({}),
        ],
        [{ text => 'x' x 2_000, password => '[Filtered]' }, undef, undef,
          undef];
    };
  };

  it 'url() removes credentials and filters sensitive query parameters' =>
    sub {
      is $scrubber->url('https://user:pass@example.com/p?token=abc&page=2'),
      'https://example.com/p?token=%5BFiltered%5D&page=2';
    };
};

runtests;
