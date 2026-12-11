use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Mock qw(spy);
use Sentry::Client;
use Sentry::DataScrubber;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;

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
        pass pw PassWord userPassWord pass_word passcode pass_phrase Passwort
        kennwort access_key accessKey AWSAccessKeyId subscription_key
        Ocp-Apim-Subscription-Key signing_key encryption_key client_key
        license_key session_key oauth_verifier SAMLResponse otp pin user_pin
        dsn SENTRY_DSN database_url DATABASE_URL webhook_url
        X-Hub-Signature-256 symfony totp TOTP_SECRET hotp authkey AuthKey
        bindpw LDAP_BINDPW ldap_bindpw dbpass DB_PASS dbpw privkey ssh_key
        sshKey pem ssl_pem hmac X-Shopify-Hmac-Sha256 client_assertion
        SAMLRequest SAMLart wpnonce _wpnonce nonce oauth_nonce code_verifier
        db_url dburl DB_URI redis_url REDIS_URL mongodb_uri MONGO_URL
        amqp_url rabbitmq_url conn_str ConnStr connstr connection_string
        ConnectionString cvv cvc cvv2 card_number cardNumber cc_number iban
        IBAN ssn _shibsession_64656661756c74 _oauth2_proxy remember_me
        rememberMe remember-me wordpress_logged_in_abc123 wordpress_sec_abc123
        .AspNetCore.Identity.Application .AspNetCore.Cookies .ASPXAUTH
        auth_tkt CASTGC ticket cas_ticket
        cookie cookies Cookie sso_cookie session_cookie authCookie
        remember_cookie cookie_value cookieValue cookie_string cookie_str
        cookie_header raw_cookie cookie_jar cookie_key set_cookie
        cookie_header_value cookie_data cookie_raw cookie_content cookie_hash
        cookies_raw cookie2 cookie_1 sessioncookie cookiejar accept_cookies
      );
      my @not_sensitive = qw(
        author authority session_count signature_version X-Amz-SignedHeaders
        sort_key primary_key keyword page passenger compass pinned
        signature_256_count code error_code zip_code status_code pem_file
        nonce_count symfony_version connection_strategy ssh_port card_type
        lesson identity_provider user_identity ticket_id ticket_count
        logged_in is_logged_in loggedInUser
        cookie_name cookie_domain cookie_path cookie_lifetime cookie_secure
        cookie_consent CookieConsent cookies_enabled cookie_name_prefix
        cookie_max_age CookieSameSite cookie_http_only cookie_banner_text
        cookie2_path
      );

      is_deeply [grep { !$scrubber->is_sensitive($_) } @names], [],
        'sensitive';
      is_deeply [grep { $scrubber->is_sensitive($_) } @not_sensitive], [],
        'not sensitive';
    };
  };

  # Spec: foundations/client/data-collection/#sensitive-denylist
  describe 'names of HTTP data' => sub {
    my @spec = qw(
      X-Auth-Token author sort_key keyword monkey session_count inside
      X-SSO-Ticket lasso identity_provider X-Identity X-JWT-Assertion
      saml_id XSRF-Cookie credentials_hint pwdHint passwd_reset
      bearer_type secret_santa TOKENS
    );
    my @plain
      = qw(Accept Content-Type page q theme lang Keep-Alive User-Agent);

    it 'are sensitive if they contain a term of the spec, in any case' =>
      sub {
        is_deeply [
          [grep { !$scrubber->is_sensitive_http($_) } @spec],
          [grep { $scrubber->is_sensitive_http($_) } @plain],
        ],
        [[], []];
      };

    it 'are told so in headers, cookies, query strings and bodies' => sub {
      my $sso = 'X-SSO-Ticket';
      is_deeply [
        $scrubber->headers({ $sso => 't', 'Keep-Alive' => 'timeout=5' }),
        $pii_scrubber->cookies({ sso_id => 's', theme => 'dark' }),
        $scrubber->params({ sort_key => 'a', page => 1 }),
        $scrubber->body({ identity_hint => 'jane', q => 'x' }),
        $scrubber->url('https://example.com/?keyword=k&page=1'),
        $scrubber->text('see https://example.com/?inside=1&page=2'),
        ],
        [
          { $sso          => '[Filtered]', 'Keep-Alive' => 'timeout=5' },
          { sso_id        => '[Filtered]', theme        => 'dark' },
          { sort_key      => '[Filtered]', page         => 1 },
          { identity_hint => '[Filtered]', q            => 'x' },
          'https://example.com/?keyword=[Filtered]&page=1',
          'see https://example.com/?inside=[Filtered]&page=2',
        ];
    };

    # They are no HTTP data, and words like "keys" or "inside" are common
    it 'are not sought in other data, e.g. variables' => sub {
      is_deeply $scrubber->event({
        exception => {
          values => [{
            stacktrace =>
              { frames => [{ vars => { '@keys' => [1], '$inside' => 1 } }] }
          }]
        }
        })->{exception}{values}[0]{stacktrace}{frames}[0]{vars},
        { '@keys' => [1], '$inside' => 1 };
    };
  };

  # Authorization codes are a credential, but "code" is a common name
  it 'filters the code of OAuth flows only' => sub {
    is_deeply [
      $scrubber->params({ code       => 'c',                  state   => 's' }),
      $scrubber->params({ grant_type => 'authorization_code', code    => 'c' }),
      $scrubber->params({ code       => 'E42',                message => 'm' }),
      $scrubber->url('https://example.com/cb?code=c&session_state=s'),
      $scrubber->url('https://example.com/?code=E42'),
      ],
      [
        { code       => '[Filtered]',         state   => 's' },
        { grant_type => 'authorization_code', code    => '[Filtered]' },
        { code       => 'E42',                message => 'm' },
        'https://example.com/cb?code=[Filtered]&session_state=[Filtered]',
        'https://example.com/?code=E42',
      ];
  };

  it 'keeps its tables unchanged' => sub {
    my $changed = eval { Sentry::DataScrubber->_COOKIE_HEADERS->{x} = 1; 1 };

    is_deeply [$changed, $scrubber->headers({ X => 'y' })],
      [undef, { X => 'y' }];
  };

  describe 'denylist' => sub {
    my $denylisting = Sentry::DataScrubber->new(
      denylist => ['customer_id', qr/\Ainternal-/i]);

    it 'adds names in any notation and regexes' => sub {
      is_deeply [map { !!$denylisting->is_sensitive($_) }
          qw(customer_id CustomerId CUSTOMER-ID X-Customer-Id Internal-Note note)
      ], [!!1, !!1, !!1, !!0, !!1, !!0];
    };

    it 'is taken from the client options' => sub {
      my $global = Sentry::Scope->get_global_scope;
      $global->set_client(
        Sentry::Client->new(_options => { denylist => 'customer_id' }));

      my $scrubber = Sentry::DataScrubber->from_current_client('mojolicious');
      $global->set_client(undef);

      is_deeply $scrubber->params(
        { customerId => 1, mojolicious => 2, other => 3 }),
        { customerId => '[Filtered]', mojolicious => '[Filtered]', other => 3 };
    };
  };

  describe 'pii_denylist' => sub {
    my %options = (pii_denylist => ['birth_date', qr/\Aphone/i]);
    my %data    = (birthDate => '1970-01-01', Phone_Mobile => '1', city => 'H');

    it 'filters personal data only without send_default_pii' => sub {
      is_deeply [
        Sentry::DataScrubber->new(%options)->params({%data}),
        Sentry::DataScrubber->new(%options, send_default_pii => 1)
          ->params({%data}),
        ],
        [
          {
            birthDate    => '[Filtered]',
            Phone_Mobile => '[Filtered]',
            city         => 'H'
          },
          {%data},
        ];
    };

    # Spec: foundations/client/data-collection/#user-set-data-and-scrubbing
    it 'leaves the user the application set alone' => sub {
      my $user_sent = sub (%options) {
        my $sentry = Sentry::Test->run(
          { dsn => 'https://key@example.com/1', %options },
          sub ($) {
            Sentry::SDK->set_user(
              { id => 7, username => 'jane', email => 'jane@example.com' });
            Sentry::SDK->capture_message('hello');
          }
        );
        return $sentry->last_event->{user};
      };

      is_deeply [
        $user_sent->(pii_denylist => [qw(username email)]),
        $user_sent->(
          pii_denylist     => [qw(username email)],
          send_default_pii => 1
        ),
        $user_sent->(),
        ],
        [map { { id => 7, username => 'jane', email => 'jane@example.com' } }
          1 .. 3];
    };

    it 'is taken from the client options' => sub {
      my $global = Sentry::Scope->get_global_scope;
      $global->set_client(
        Sentry::Client->new(_options => { pii_denylist => 'birth_date' }));
      my $scrubber = Sentry::DataScrubber->from_current_client;
      $global->set_client(undef);

      is_deeply $scrubber->params({ birth_date => 1, city => 'H' }),
        { birth_date => '[Filtered]', city => 'H' };
    };
  };

  describe 'headers()' => sub {
    # Set by proxies and CDNs, which may authenticate the user
    my @personal = qw(
      CF-Connecting-IPv6 Fly-Client-IP X-Azure-ClientIP X-Appengine-User-IP
      Remote-User HTTP_X_REMOTE_USER X-Forwarded-User X-Forwarded-Email
      X-Forwarded-Preferred-Username X-Amzn-Oidc-Identity X-Amzn-Oidc-Data
      X-MS-Client-Principal X-MS-Client-Principal-Name
      X-MS-Client-Principal-Id X-Goog-Authenticated-User-Email
      X-Goog-Authenticated-User-Id X-Userinfo X-SSL-Client-Cert
      X-SSL-Client-S-DN X-Forwarded-Client-Cert
      X-SSL-Client-DN X-Client-Cert X-ARR-ClientCert X-Amzn-Mtls-Clientcert
      X-Amzn-Mtls-Clientcert-Subject X-Forwarded-Groups
      Cf-Access-Authenticated-User-Email
    );
    my %headers = (
      'Content-Type'             => 'text/html',
      'authorization'            => 'Bearer abc',
      'COOKIE'                   => 'lang=de; session=abc',
      'X-Api-Key'                => 'abc',
      'X-Forwarded-For'          => '192.0.2.1',
      'HTTP_AUTHORIZATION'       => 'Basic abc',
      'HTTP_COOKIE'              => 'lang=de;sessionid=abc',
      'HTTP_X_CSRF_TOKEN'        => 'abc',
      'HTTP_ACCEPT'              => 'text/html',
      'Proxy-Authorization'      => 'Basic abc',
      'HTTP_TRUE_CLIENT_IP'      => '192.0.2.1',
      'CF-Connecting-IP'         => '192.0.2.1',
      'X-Client-IP'              => '192.0.2.1',
      'X-Cluster-Client-IP'      => '192.0.2.1',
      'Fastly-Client-IP'         => '192.0.2.1',
      'X-Forwarded'              => 'for=192.0.2.1',
      'Forwarded-For'            => '192.0.2.1',
      'X-Real-IP'                => '192.0.2.1',
      'Forwarded'                => 'for=192.0.2.1',
      'Client-IP'                => '192.0.2.1',
      'X-Original-Forwarded-For' => '192.0.2.1',
      'X-Envoy-External-Address' => '192.0.2.1',
      'X-ProxyUser-Ip'           => '192.0.2.1',
      map { ($_ => 'alice@example.com') } @personal,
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
          'Content-Type'             => 'text/html',
          'HTTP_ACCEPT'              => 'text/html',
          'COOKIE'                   => '[Filtered]',
          'HTTP_COOKIE'              => '[Filtered]',
          'X-Forwarded-For'          => '[Filtered]',
          'HTTP_TRUE_CLIENT_IP'      => '[Filtered]',
          'CF-Connecting-IP'         => '[Filtered]',
          'X-Client-IP'              => '[Filtered]',
          'X-Cluster-Client-IP'      => '[Filtered]',
          'Fastly-Client-IP'         => '[Filtered]',
          'X-Forwarded'              => '[Filtered]',
          'Forwarded-For'            => '[Filtered]',
          'X-Real-IP'                => '[Filtered]',
          'Forwarded'                => '[Filtered]',
          'Client-IP'                => '[Filtered]',
          'X-Original-Forwarded-For' => '[Filtered]',
          'X-Envoy-External-Address' => '[Filtered]',
          'X-ProxyUser-Ip'           => '[Filtered]',
          map { ($_ => '[Filtered]') } @personal,
        };
    };

    # The cookies are sent apart, scrubbed by name
    it 'keeps personal data but filters credentials and cookie headers'
      . ' with send_default_pii' => sub {
        is_deeply $pii_scrubber->headers(
          { %headers, 'Set-Cookie' => 'id=1; Path=/' }), {
          %headers, %credentials,
          # Terms of the spec's denylist
          map({ ($_ => '[Filtered]') } grep {/auth|identity/i} @personal),
          'COOKIE'      => '[Filtered]',
          'HTTP_COOKIE' => '[Filtered]',
          'Set-Cookie'  => '[Filtered]',
          };
      };

    it 'scrubs URLs in headers' => sub {
      is_deeply $scrubber->headers({
        Referer            => 'https://u:p@example.com/reset?token=abc&a=1',
        Origin             => 'https://example.com',
        'X-Original-URL'   => '/login?password=abc',
        HTTP_X_REWRITE_URL => '/login?password=abc#x',
        'X-Forwarded-Uri'  => '/login?password=abc',
        }),
        {
          Referer          => 'https://example.com/reset?token=[Filtered]&a=1',
          Origin           => 'https://example.com',
          'X-Original-URL' => '/login?password=[Filtered]',
          HTTP_X_REWRITE_URL => '/login?password=[Filtered]',
          'X-Forwarded-Uri'  => '/login?password=[Filtered]',
        };
    };

    it 'scrubs repeated headers' => sub {
      is_deeply $pii_scrubber->headers({
        Referer     => ['https://u:p@example.com/', 'https://example.com/'],
        'X-Api-Key' => ['a',                        'b']
        }),
        {
          Referer     => ['https://example.com/', 'https://example.com/'],
          'X-Api-Key' => ['[Filtered]',           '[Filtered]']
        };
    };
  };

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing:
# integrations scrub what they collect when they collect it
  it 'event() leaves what integrations collect alone' => sub {
    my %event = (
      message     => 'https://jane:pw@example.com/',
      logentry    => { message => 'Bearer abcdefghijklmnop1234' },
      breadcrumbs => [{ message => 'x', data => { password => 'p' } }],
      request     => { cookies => 'session=abc', data => { password => 'p' } },
    );

    is_deeply $scrubber->event({%event}), \%event;
  };

  # Variables are named with their sigil: "$cookie" is a cookie as well
  describe 'variables of stack frames' => sub {
    my $vars_sent = sub ($scrubber, %vars) {
      my $frame = { function => 'main::login', vars => \%vars };
      return $scrubber->event({
        exception => { values => [{ stacktrace => { frames => [$frame] } }] }
      })->{exception}{values}[0]{stacktrace}{frames}[0]{vars};
    };
    my %vars = (
      '$cookie'          => 'sso=abc',
      '$sso_cookie'      => 'abc',
      '%cookies'         => { sso => 'abc' },
      '@cookie_jar'      => ['abc'],
      '$HTTP_COOKIE'     => 'sso=abc',
      '$session'         => 'abc',
      '$x_forwarded_for' => '192.0.2.1',
      '$ip_address'      => '192.0.2.1',
      '$referer'         => 'https://example.com/?token=abc',
      '$cookie_domain'   => '.example.com',
      '$user'            => 'jane',
    );
    my %credentials = (
      '$cookie'      => '[Filtered]',
      '$sso_cookie'  => '[Filtered]',
      '%cookies'     => '[Filtered]',
      '@cookie_jar'  => '[Filtered]',
      '$HTTP_COOKIE' => '[Filtered]',
      '$session'     => '[Filtered]',
      '$referer'     => 'https://example.com/?token=[Filtered]',
    );

    it 'are scrubbed like keys of their name' => sub {
      is_deeply $vars_sent->($scrubber, %vars),
        {
          %vars, %credentials,
          '$x_forwarded_for' => '[Filtered]',
          '$ip_address'      => '[Filtered]',
        };
    };

    it 'keep personal data with send_default_pii' => sub {
      is_deeply $vars_sent->($pii_scrubber, %vars), { %vars, %credentials };
    };

    it 'filter the code of OAuth flows' => sub {
      is_deeply [
        $vars_sent->($scrubber, '$code' => 'c',   '$state'   => 's'),
        $vars_sent->($scrubber, '$code' => 'E42', '$message' => 'm'),
        ],
        [
          { '$code' => '[Filtered]', '$state'   => 's' },
          { '$code' => 'E42',        '$message' => 'm' },
        ];
    };

    it 'are matched by the regexes of the denylist with and without sigil' =>
      sub {
        my $denylisting = Sentry::DataScrubber->new(
          denylist => [qr/\Acustomer\z/, qr/\A\$order\z/]);

        is_deeply $vars_sent->(
          $denylisting,
          '%customer'  => { id => 1 },
          '$customers' => 2,
          '$order'     => 3,
          '@order'     => [4],
        ),
        {
          '%customer'  => '[Filtered]',
          '$customers' => 2,
          '$order'     => '[Filtered]',
          '@order'     => [4],
        };
      };
  };

  it 'breadcrumb() scrubs its data and message' => sub {
    is_deeply $scrubber->breadcrumb({
      category => 'auth',
      message  => 'Fetched https://jane:pw@example.com/?token=abc',
      data     => { password => 'p', 'X-Forwarded-For' => '192.0.2.1' },
      }),
      {
        category => 'auth',
        message  => 'Fetched https://example.com/?token=[Filtered]',
        data => { password => '[Filtered]', 'X-Forwarded-For' => '[Filtered]' },
      };
  };

  # A nameless cookie is kept under the empty name (see
  # Sentry::Instrumentation::Web::RequestData->parse_cookies)
  it 'cookies() only with send_default_pii, nameless ones filtered' => sub {
    is_deeply [
      $scrubber->cookies({ lang => 'de' }),
      $pii_scrubber->cookies(
        { lang => 'de', session_id => 'abc', '' => ['t1', 't2'] }
      ),
      ],
      [undef, { lang => 'de', session_id => '[Filtered]', '' => '[Filtered]' }];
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
      editor   => 'joe',
      Password => 'secret',
      nested   => [{ api_key => 'abc', page => 2 }],
      }),
      {
        user     => 'jane',
        editor   => 'joe',
        Password => '[Filtered]',
        nested   => [{ api_key => '[Filtered]', page => 2 }],
      };
  };

  # The data of events is normalized before, that of other callers may not be
  it 'params() and event_data() break cycles' => sub {
    my %node = (name => 'a', password => 'p');
    $node{children} = [\%node];
    local $SIG{ALRM} = sub { die "endless recursion\n" };
    alarm 5;
    my @scrubbed = eval {
      (
        $scrubber->params({ tree => \%node }),
        $scrubber->event_data({ tree => \%node })
      );
    };
    alarm 0;
    my $tree = {
      name     => 'a',
      password => '[Filtered]',
      children => ['[Circular ~]'],
    };

    is_deeply [$@, @scrubbed], ['', { tree => $tree }, { tree => $tree }];
  };

  # Perl passes named arguments as lists: (user => 'jane', password => ...)
  describe 'lists of names and values' => sub {
    it 'filter the values of sensitive names' => sub {
      is_deeply $scrubber->params({
        login   => [user     => 'jane', password => 'S3cret!'],
        options => [-api_key => 'k',    -Retries => 3],
        nested  => [[token => { a => 1 }, page => 2]],
        cut     => [a => 1, secret => 2, '[MaxProperties ~]'],
        }),
        {
          login   => [user     => 'jane',       password => '[Filtered]'],
          options => [-api_key => '[Filtered]', -Retries => 3],
          nested  => [[token => '[Filtered]', page => 2]],
          cut     => [a => 1, secret => '[Filtered]', '[MaxProperties ~]'],
        };
    };

    it 'are told by names at every even position' => sub {
      my @lists = (
        [qw(name password email phone)],
        [qw(password secret other)],
        [1,          'password', 2,          'secret'],
        ['a b',      1,          'password', 'secret'],
        [{ a => 1 }, 1,          'password', 'secret'],
        [undef,      1,          'password', 'secret'],
      );

      is_deeply $scrubber->params({ lists => \@lists }), { lists => \@lists };
    };
  };

  describe 'text()' => sub {
    my $key = join "\n", '-----BEGIN RSA PRIVATE KEY-----',
      'MIIEpAIBAAKCAQEA', 'q2Lk9F0', '-----END RSA PRIVATE KEY-----';

    it 'removes credentials from URLs' => sub {
      is $scrubber->text(
            'GET https://admin:hunter2@api.example.com/v1?token=a&x=1 '
          . 'and redis://:pw@cache:6379/0, http://example.com/a#b c'),
        'GET https://api.example.com/v1?token=[Filtered]&x=1 '
        . 'and redis://cache:6379/0, http://example.com/a#b c';
    };

    # Unlike url(), which removes it: text keeps what it can
    it 'filters fragments only of parameters, keeps punctuation' => sub {
      is_deeply [
        map { $scrubber->text($_) } 'see https://app.example.com/#/users/42.',
        'https://example.com/cb#access_token=abc&state=1',
        '(see https://example.com/?token=abc).',
        ],
        [
          'see https://app.example.com/#/users/42.',
          'https://example.com/cb#access_token=[Filtered]&state=1',
          '(see https://example.com/?token=[Filtered]).',
        ];
    };

    # Data scrubbed before (e.g. a URL a span recorded) is scrubbed again
    # with the span's attributes
    it 'keeps brackets a URL opened, e.g. of a value filtered before' => sub {
      is_deeply [
        map { $scrubber->text($_) } 'http://h/soap?token=[Filtered]',
        '(see http://h/?token=[Filtered]).',
        'http://h/wiki/A_(b)',
        ],
        [
          'http://h/soap?token=[Filtered]',
          '(see http://h/?token=[Filtered]).',
          'http://h/wiki/A_(b)',
        ];
    };

    it 'filters passwords of DBI data sources' => sub {
      is $scrubber->text('DBI connect(dbi:Pg:dbname=x;host=db;password=pw)'),
        'DBI connect(dbi:Pg:dbname=x;host=db;password=[Filtered])';
    };

    it 'filters bearer tokens and basic credentials' => sub {
      is_deeply [
        map { $scrubber->text($_) } 'Authorization: Bearer eyJhbGciOi.x-y_z',
        'bearer abc123',
        'Basic dXNlcjpwYXNz',
        'Basic settings',
        'Basic',
        ],
        [
          'Authorization: Bearer [Filtered]',
          'bearer [Filtered]',
          'Basic [Filtered]',
          'Basic settings', 'Basic',
        ];
    };

    it 'filters private keys line by line, also cut ones' => sub {
      is_deeply [
        $scrubber->text("key: $key\n"),
        $scrubber->text(substr $key, 0, 45),
        $scrubber->text('-----BEGIN CERTIFICATE-----'),
        ],
        [
            "key: -----BEGIN RSA PRIVATE KEY-----\n[Filtered]\n[Filtered]\n"
          . "-----END RSA PRIVATE KEY-----\n",
          "-----BEGIN RSA PRIVATE KEY-----\n[Filtered]",
          '-----BEGIN CERTIFICATE-----',
        ];
    };

    it 'keeps other text and values' => sub {
      my @values = (
        'plain',                 'user@example.com',
        'https://example.com/p', 42,
        undef,                   'a://',
        'Bearer',                'Missing bearer token in request',
        "# Bearer\nmy \$x",      'dbi:SQLite:dbname=app.db',
      );
      is_deeply [map { $scrubber->text($_) } @values], \@values;
    };

    it 'scrubs the values of params() and breadcrumbs' => sub {
      my %data = (
        endpoint => 'https://admin:hunter2@api.example.com/v1?token=abc&x=1',
        cfg      => { db => { conn => 'postgres://u:pw@db/x' } },
        header   => ['Bearer eyJhbGciOi'],
      );
      my %scrubbed = (
        endpoint => 'https://api.example.com/v1?token=[Filtered]&x=1',
        cfg      => { db => { conn => 'postgres://db/x' } },
        header   => ['Bearer [Filtered]'],
      );

      is_deeply [
        $scrubber->params(\%data),
        $scrubber->breadcrumb({ data => \%data })->{data},
        $scrubber->headers({ 'X-Upstream' => $data{endpoint} }),
        ],
        [\%scrubbed, \%scrubbed, { 'X-Upstream' => $scrubbed{endpoint} }];
    };
  };

  # Spec: foundations/client/data-collection/#file-path-collection
  describe 'file_name()' => sub {
    my @paths = (
      '/srv/exports/jane-doe.zip', 'C:\\Users\\jane\\cv.PDF',
      'archive.tar.gz',            '/srv/data/',
      'invoice.janedoe',           'report.2024',
      'README',                    '.profile',
      '',                          '/',
      undef,
    );

    it 'keeps only a common extension without send_default_pii' => sub {
      is_deeply [map { $scrubber->file_name($_) } @paths],
        [
          '[Filtered].zip', '[Filtered].PDF',
          '[Filtered].gz',  '[Filtered]',
          '[Filtered]',     '[Filtered]',
          '[Filtered]',     '[Filtered]',
          undef,            undef,
          undef,
        ];
    };

    it 'keeps the extensions of common image formats' => sub {
      is_deeply [map { $scrubber->file_name("jane.$_") }
          qw(avif eps heic heif ico psd)],
        [map {"[Filtered].$_"} qw(avif eps heic heif ico psd)];
    };

    it 'gives the base name with send_default_pii' => sub {
      is_deeply [map { $pii_scrubber->file_name($_) } @paths],
        [
          'jane-doe.zip',    'cv.PDF',      'archive.tar.gz', 'data',
          'invoice.janedoe', 'report.2024', 'README',         '.profile',
          undef,             undef,         undef,
        ];
    };
  };

  describe 'source_code()' => sub {
    it 'masks literals assigned to sensitive names' => sub {
      my @lines = (
        q{my $password = 'S3cret';},
        q{connect(user => 'jane', password => "S3cret", port => 5432);},
        q{$self->{api_key} = q(abc);  $h{'token'} = qq{x y};},
        q{  "client_secret": "abc",},
        q{[% SET db_pass = 'S3cret' %]},
        q{-password => 'a\'b', -user => 'jane'},
        q{my $config = '{"secret": "abc"}';},
        q{my $token = 'unclosed},
        q{my $password = ''; if ($password eq 'x') {}},
        q{my $url = 'https://jane:pw@example.com/';},
        q{my $secret = 'a\\\\'; my $b = 1;},
        q{$args{password} //= 'pw'; $o->{token} ||= "t"; $pin .= '1';},
        q{my $sso_cookie = 'abc';},
      );

      is_deeply [split /\n/, $scrubber->source_code(join "\n", @lines), -1],
        [
          q{my $password = '[Filtered]';},
          q{connect(user => 'jane', password => "[Filtered]", port => 5432);},
          q{$self->{api_key} = q([Filtered]);  $h{'token'} = qq{[Filtered]};},
          q{  "client_secret": "[Filtered]",},
          q{[% SET db_pass = '[Filtered]' %]},
          q{-password => '[Filtered]', -user => 'jane'},
          q{my $config = '{"secret": "[Filtered]"}';},
          q{my $token = '[Filtered]},
          q{my $password = ''; if ($password eq 'x') {}},
          q{my $url = 'https://example.com/';},
          q{my $secret = '[Filtered]'; my $b = 1;},
          q{$args{password} //= '[Filtered]'; $o->{token} ||= "[Filtered]"; }
          . q{$pin .= '[Filtered]';},
          q{my $sso_cookie = '[Filtered]';},
        ];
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
        Sentry::DataScrubber->new(max_request_body_size => 'none')
          ->body({ a => 1 }),
        $scrubber->body({}),
        ],
        [{ text => 'x' x 2_000, password => '[Filtered]' }, undef, undef,
          undef];
    };

    # Like json_body(): a big body costs nothing to drop
    it 'leaves out a too big body before scrubbing it' => sub {
      my $small = Sentry::DataScrubber->new(max_request_body_size => 'small');
      my $is_sensitive = spy('Sentry::DataScrubber', 'is_sensitive');

      is_deeply [
        $small->body({ map { ("field$_" => 'x' x 10) } 1 .. 1000 }),
        $is_sensitive->calls
        ],
        [undef, []];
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

  it 'key() shows ids and tokens of keys and paths only with send_default_pii'
    => sub {
      my @keys = (
        'session:3f9a1c2e7b5d4a6f8e0c1b2a3d4e5f60', 'user:42:profile',
        'reset/Xk3_aB9-QpZ2r7LmWv8yT4',             'page:about-us',
        '/reports/7f3a9c1e/q3.pdf',                 undef,
      );

      is_deeply [
        [map { $scrubber->key($_) } @keys],
        [map { $pii_scrubber->key($_) } @keys],
      ],
      [
        [
          'session:*',         'user:*:profile',
          'reset/*',           'page:about-us',
          '/reports/*/q3.pdf', undef,
        ],
        \@keys,
      ];
    };

  # Personal data whatever the parameter is called; handles, file names
  # and versions are no addresses, nor is a doubly escaped "@" (%2540)
  it
    'filters query values that are mail addresses without send_default_pii' =>
    sub {
      my $url
      = 'https://example.com/p?to=jane@example.com&cc=jane%40example.org'
      . '&img=logo@2x.png&v=pkg@1.2.3&h=@jane&d=jane%2540example.com&page=2'
      . '#x=jane@example.com';
      my $filtered = 'https://example.com/p?to=[Filtered]&cc=[Filtered]'
      . '&img=logo@2x.png&v=pkg@1.2.3&h=@jane&d=jane%2540example.com&page=2';
      my $params = {
        to   => 'jane@example.com',
        cc   => ['a@b.org', 'x'],
        user => { email => 'jane@example.com' },
        d    => 'jane%40example.com',
        n    => 2,
      };
      my $pii = Sentry::DataScrubber->new(send_default_pii => 1);

      is_deeply [
        $scrubber->url($url), $scrubber->query_params($params),
        $pii->url($url),      $pii->query_params($params),
      ],
      [
        $filtered,
        {
          to   => '[Filtered]',
          cc   => ['[Filtered]', 'x'],
          user => { email => '[Filtered]' },
          d    => 'jane%40example.com',
          n    => 2,
        },
        $url =~ s/#.*//r,
        $params,
      ];
    };

  describe 'url()' => sub {
    it 'removes credentials and filters sensitive query parameters' => sub {
      is $scrubber->url('https://user:pass@example.com/p?token=abc&page=2'),
        'https://example.com/p?token=[Filtered]&page=2';
    };

    it 'masks mail addresses in the path only without send_default_pii' =>
      sub {
        my $url = 'https://example.com/users/jane@example.com/a%40b.org/7';
        is_deeply [
          $scrubber->url($url),
          Sentry::DataScrubber->new(send_default_pii => 1)->url($url),
          $scrubber->outgoing_url($url)->to_string,
        ],
        [
          'https://example.com/users/*/*/7', $url,
          'https://example.com/users/*/*/7',
        ];
      };

    it 'removes the fragment' => sub {
      is $scrubber->url('https://example.com/cb#access_token=abc&state=1'),
        'https://example.com/cb';
    };
  };

  describe 'outgoing_url()' => sub {
    my $url
      = 'https://jane:pw@example.com/reset/3f9a8b7c6d5e4f3a2b1c/42/7.json'
      . '?token=abc&page=2#access_token=xyz&state=1';

    # Values may name people (search terms, mail addresses, ids of users)
    it 'filters the values of query and fragment, masks tokens of the path' =>
      sub {
        is $scrubber->outgoing_url($url)->to_string,
          'https://example.com/reset/*/42/7.json'
        . '?token=[Filtered]&page=[Filtered]'
        . '#access_token=[Filtered]&state=[Filtered]';
      };

    # A part without name is a value, often a token or a signature
    it 'filters parts of the query without name like values' => sub {
      my $url = 'https://example.com/dl?3f9a8b7c6d5e&&page=2#top';
      is_deeply [
        $scrubber->outgoing_url($url)->to_string,
        Sentry::DataScrubber->new(send_default_pii => 1)
          ->outgoing_url($url)
          ->to_string
        ],
        ['https://example.com/dl?[Filtered]&&page=[Filtered]#top', $url];
    };

    it 'masks tokens in the parts of a segment, numbers stay' => sub {
      is_deeply [
        map { $scrubber->outgoing_url("https://example.com$_")->to_string }
          '/api/developer/2:a1B2c3D4e5F6g7H8i9J0kL:Zy9Xw8Vu7Ts6Rq5Po4Nm3/u/42',
        '/items/1,2,3/files/42:3f9a1c2b7d6e'
        ],
        [
          'https://example.com/api/developer/*/u/42',
          'https://example.com/items/1,2,3/files/42:*'
        ];
    };

    it 'keeps the path and values but sensitive ones with send_default_pii' =>
      sub {
        is(
          Sentry::DataScrubber->new(send_default_pii => 1)
          ->outgoing_url($url)
          ->to_string,
          'https://example.com/reset/3f9a8b7c6d5e4f3a2b1c/42/7.json'
          . '?token=[Filtered]&page=2#access_token=[Filtered]&state=1'
        );
      };
  };

  describe 'event_query()' => sub {
    it 'keeps only the names without send_default_pii' => sub {
      is_deeply [
        $scrubber->event_query('a=1;b=2&flag&c='),
        Sentry::DataScrubber->new(send_default_pii => 1)
          ->event_query('a=1;b=2&flag&c='),
        $scrubber->event_query(undef),
        ],
        [
          'a=[Filtered];b=[Filtered]&[Filtered]&c=[Filtered]',
          'a=1;b=2&flag&c=', undef
        ];
    };
  };

  describe 'fragment()' => sub {
    it_each 'filters %s as %s' => [
      ['access_token=xyz&state=1',  'access_token=[Filtered]&state=1'],
      ['/callback?token=abc&tab=2', '/callback?token=[Filtered]&tab=2'],
      ['/a?b?token=abc',            '/a?b?token=[Filtered]'],
      ['details',                   'details'],
      ['/settings',                 '/settings'],
    ] => sub ($fragment, $filtered) {
      is $scrubber->fragment($fragment), $filtered;
    };
  };

  # CGI.pm writes ";" between query parameters by default
  it 'filters query parameters separated by semicolons' => sub {
    is_deeply [
      $scrubber->url('https://example.com/cb?a=1;token=abc&b=2;;c'),
      Sentry::DataScrubber->new(send_default_pii => 1)
        ->outgoing_url('https://example.com/x?a=1;api_key=abc')
        ->query,
      $scrubber->headers(
        { HTTP_REFERER => 'https://example.com/?view=1;password=abc' }
      ),
      ],
      [
        'https://example.com/cb?a=1;token=[Filtered]&b=2;;c',
        'a=1;api_key=[Filtered]',
        { HTTP_REFERER => 'https://example.com/?view=1;password=[Filtered]' },
      ];
  };
};

runtests;
