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

  describe 'is_sensitive()' => sub {
    it 'matches credentials on word boundaries in any notation' => sub {
      my @names = qw(
        password Password new_password passwordConfirmation passwd mysql_pwd
        client_secret auth_token accessToken authenticity_token
        HTTP_AUTHORIZATION Proxy-Authorization X-Amz-Credential
        api_key apiKey X-Api-Key x_api_key private_key privateKey
        csrftoken HTTP_X_CSRF_TOKEN X-XSRF-TOKEN _csrf csrfmiddlewaretoken
        session sessionid sessionId X-Session-Id laravel_session PHPSESSID
        JSESSIONID connect.sid bearer jwt X-Amz-Signature sig key
        accesstoken authtoken clientsecret password1 password2 userPassword
      );
      my @not_sensitive = qw(
        author authority session_count signature_version X-Amz-SignedHeaders
        sort_key primary_key keyword page passenger
      );

      is_deeply [grep { !$scrubber->is_sensitive($_) } @names], [],
        'sensitive';
      is_deeply [grep { $scrubber->is_sensitive($_) } @not_sensitive], [],
        'not sensitive';
    };
  };

  describe 'headers()' => sub {
    my %headers = (
      'Content-Type'        => 'text/html',
      'authorization'       => 'Bearer abc',
      'COOKIE'              => 'lang=de; session=abc',
      'X-Api-Key'           => 'abc',
      'X-Forwarded-For'     => '192.0.2.1',
      'HTTP_AUTHORIZATION'  => 'Basic abc',
      'HTTP_COOKIE'         => 'lang=de;sessionid=abc',
      'HTTP_X_CSRF_TOKEN'   => 'abc',
      'HTTP_ACCEPT'         => 'text/html',
      'Proxy-Authorization' => 'Basic abc',
      'HTTP_TRUE_CLIENT_IP' => '192.0.2.1',
      'CF-Connecting-IP'    => '192.0.2.1',
      'X-Client-IP'         => '192.0.2.1',
      'X-Cluster-Client-IP' => '192.0.2.1',
      'Fastly-Client-IP'    => '192.0.2.1',
      'X-Forwarded'         => 'for=192.0.2.1',
      'Forwarded-For'       => '192.0.2.1',
      'X-Real-IP'           => '192.0.2.1',
      'Forwarded'           => 'for=192.0.2.1',
    );
    my %credentials = (
      'authorization'       => '[Filtered]',
      'X-Api-Key'           => '[Filtered]',
      'HTTP_AUTHORIZATION'  => '[Filtered]',
      'HTTP_X_CSRF_TOKEN'   => '[Filtered]',
      'Proxy-Authorization' => '[Filtered]',
    );

    it 'filters credentials and personal data case-insensitively' => sub {
      is_deeply $scrubber->headers(\%headers),
        {
          %credentials,
          'Content-Type'        => 'text/html',
          'HTTP_ACCEPT'         => 'text/html',
          'COOKIE'              => '[Filtered]',
          'HTTP_COOKIE'         => '[Filtered]',
          'X-Forwarded-For'     => '[Filtered]',
          'HTTP_TRUE_CLIENT_IP' => '[Filtered]',
          'CF-Connecting-IP'    => '[Filtered]',
          'X-Client-IP'         => '[Filtered]',
          'X-Cluster-Client-IP' => '[Filtered]',
          'Fastly-Client-IP'    => '[Filtered]',
          'X-Forwarded'         => '[Filtered]',
          'Forwarded-For'       => '[Filtered]',
          'X-Real-IP'           => '[Filtered]',
          'Forwarded'           => '[Filtered]',
        };
    };

    it 'keeps personal data but filters credentials with send_default_pii' =>
      sub {
        is_deeply $pii_scrubber->headers(\%headers),
        {
          %headers, %credentials,
          'COOKIE'      => 'lang=de; session=[Filtered]',
          'HTTP_COOKIE' => 'lang=de;sessionid=[Filtered]',
        };
      };

    it 'filters sensitive cookies of Set-Cookie' => sub {
      is_deeply $pii_scrubber->headers({
        'Set-Cookie' => 'sessionid=abc; Path=/; HttpOnly', }),
        { 'Set-Cookie' => 'sessionid=[Filtered]; Path=/; HttpOnly' };
    };

    it 'filters sensitive cookies of joined Cookie headers' => sub {
      is_deeply $pii_scrubber->headers(
        { Cookie => 'lang=de, PHPSESSID = abc;csrftoken=x=y' }),
        { Cookie => 'lang=de, PHPSESSID = [Filtered];csrftoken=[Filtered]' };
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
      author   => 'joe',
      Password => 'secret',
      nested   => [{ api_key => 'abc', page => 2 }],
      }),
      {
        user     => 'jane',
        author   => 'joe',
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

  describe 'json_body()' => sub {
    it 'decodes and scrubs JSON' => sub {
      is_deeply $scrubber->json_body(
        '{"user":{"name":"jane","password":"secret"},"items":[1,2]}'),
        {
          user  => { name => 'jane', password => '[Filtered]' },
          items => [1, 2]
        };
    };

    it 'leaves out empty, invalid and too big bodies' => sub {
      my $big = '{"text":"' . ('x' x 2_000) . '"}';

      is_deeply [
        $scrubber->json_body(undef),
        $scrubber->json_body(''),
        $scrubber->json_body('password=secret'),
        Sentry::DataScrubber->new(max_request_body_size => 'small')
          ->json_body($big),
        Sentry::DataScrubber->new(max_request_body_size => 'always')
          ->json_body($big),
        ],
        [undef, undef, undef, undef, { text => 'x' x 2_000 }];
    };
  };

  describe 'url()' => sub {
    it 'removes credentials and filters sensitive query parameters' => sub {
      is $scrubber->url('https://user:pass@example.com/p?token=abc&page=2'),
        'https://example.com/p?token=%5BFiltered%5D&page=2';
    };

    it 'removes the fragment' => sub {
      is $scrubber->url('https://example.com/cb#access_token=abc&state=1'),
        'https://example.com/cb';
    };
  };
};

runtests;
