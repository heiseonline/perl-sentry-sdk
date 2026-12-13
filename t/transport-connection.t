use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(stderr_of);
use IO::Socket::SSL ();
use Sentry::Internal::Transport::Connection;
use Test::More;

use constant PROXY_VARIABLES => qw(
  http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY
),
  qw(CGI_HTTP_PROXY no_proxy NO_PROXY REQUEST_METHOD);

# [proxy, warnings] for a Sentry at $url, with only %env in the environment
sub proxy_for($url, $env, %options) {
  local @ENV{+PROXY_VARIABLES};
  delete @ENV{+PROXY_VARIABLES};
  @ENV{keys $env->%*} = values $env->%*;

  my $proxy;
  my $stderr = stderr_of {
    $proxy = Sentry::Internal::Transport::Connection->new(
      url => $url,
      %options,
    )->proxy;
  };
  return [$proxy, [split /\n/, $stderr]];
}

use constant HTTPS => 'https://sentry.example.com/api/1';
use constant HTTP => 'http://sentry.example.com/api/1';
use constant PROXY => 'http://proxy.example.com:3128';

subtest 'proxy from the options' => sub {
  is_deeply
    [
      proxy_for(HTTPS, {}, https_proxy => PROXY),
      proxy_for(HTTPS, {}, http_proxy => PROXY),
      proxy_for(HTTPS, {}, https_proxy => '', http_proxy => PROXY),
      proxy_for(HTTP, {}, https_proxy => PROXY),
      proxy_for(HTTP, { http_proxy => PROXY }, http_proxy => ''),
      proxy_for(HTTPS, { no_proxy => '*' }, https_proxy => PROXY),
    ],
    [
      [PROXY, []],
      [PROXY, []],
      [PROXY, []],
      [undef, []],
      [undef, []],
      [PROXY, []],
    ],
    'an https Sentry falls back to http_proxy; empty means none; no_proxy ' .
      'is for the environment';
};

subtest 'proxy from the environment of the scheme' => sub {
  is_deeply
    [
      proxy_for(HTTPS, { https_proxy => PROXY }),
      proxy_for(HTTPS, { HTTPS_PROXY => PROXY }),
      proxy_for(HTTPS, { all_proxy => PROXY }),
      proxy_for(HTTPS, { http_proxy => PROXY }),
      proxy_for(HTTP, { http_proxy => PROXY }),
      proxy_for(HTTP, { HTTP_PROXY => PROXY }),
      proxy_for(HTTP, { https_proxy => PROXY }),
    ],
    [
      [PROXY, []],
      [PROXY, []],
      [PROXY, []],
      [undef, []],
      [PROXY, []],
      [PROXY, []],
      [undef, []],
    ];
};

subtest 'never HTTP_PROXY in CGI requests, where clients set it' => sub {
  is_deeply proxy_for(HTTP, { REQUEST_METHOD => 'GET', HTTP_PROXY => PROXY }), [
    undef,
    [],
  ];
};

# Win32's %ENV ignores the case of names: http_proxy is HTTP_PROXY there
subtest 'CGI_HTTP_PROXY in CGI requests, never http_proxy on Windows' => sub {
  my %cgi = (REQUEST_METHOD => 'GET');
  my @unix = map { proxy_for(HTTP, { %cgi, $_ => PROXY })->[0] } qw(
    http_proxy CGI_HTTP_PROXY
  );
  local $^O = 'MSWin32';
  my @windows = map { proxy_for(HTTP, { %cgi, $_ => PROXY })->[0] } qw(
    http_proxy CGI_HTTP_PROXY
  );
  is_deeply [@unix, @windows], [PROXY, PROXY, undef, PROXY];
};

subtest 'no_proxy' => sub {
  my @no_proxy = (
    'sentry.example.com',
    '.example.com',
    'example.com',
    'other.example, *',
    'SENTRY.example.com:443',
    'ample.com',
    'other.example',
  );
  is_deeply
    [
      map {
        proxy_for(HTTPS, { https_proxy => PROXY, no_proxy => $_ })->[0]
      } @no_proxy,
    ],
    [undef, undef, undef, undef, undef, PROXY, PROXY];
};

subtest 'a proxy without scheme is an http proxy' => sub {
  is_deeply proxy_for(HTTPS, { https_proxy => 'proxy.example.com:3128' }), [
    PROXY,
    [],
  ];
};

subtest 'an unusable proxy is ignored, warning without its value' => sub {
  is_deeply
    [
      proxy_for(HTTPS, {
        https_proxy => 'https://user:secret@proxy.example.com/',
        all_proxy => PROXY,
      }),
      proxy_for(
        HTTPS,
        {},
        https_proxy => 'socks5://user:secret@proxy.example.com',
      ),
    ],
    [
      [
        PROXY,
        [
          '[Sentry::Transport::Connection] WARNING: Ignoring the proxy of the environment variable ' .
            'https_proxy: not an http:// URL',
        ],
      ],
      [
        undef,
        [
          '[Sentry::Transport::Connection] WARNING: Ignoring the proxy of the option https_proxy: ' .
            'not an http:// URL',
        ],
      ],
    ];
};

subtest 'only proxies HTTP::Tiny can use' => sub {
  my @unusable = (
    'http://proxy.example.com:3128/squid',
    'http://proxy.example.com?x',
    'http://proxy.example.com:abc',
    'http://[::1]:3128',
    'http://proxy.example.com#x',
    'http://',
  );
  is_deeply
    [
      map { proxy_for(HTTPS, {}, https_proxy => $_)->[0] }
        @unusable,
        'http://proxy.example.com:3128/',
        'http://u:p@proxy.example.com',
    ],
    [(undef) x @unusable, PROXY . '/', 'http://u:p@proxy.example.com'];
};

subtest 'certificates are verified against ca_certs or the defaults' => sub {
  is_deeply
    [
      Sentry::Internal::Transport::Connection->new(url => HTTPS)->ssl_options,
      Sentry::Internal::Transport::Connection->new(
        url => HTTPS,
        ca_certs => '/ca.pem',
      )->ssl_options,
      Sentry::Internal::Transport::Connection->new(
        url => HTTP,
        ca_certs => '/ca.pem',
      )->ssl_options,
    ],
    [
      {
        SSL_verify_mode => IO::Socket::SSL::SSL_VERIFY_PEER(),
        IO::Socket::SSL::default_ca(),
      },
      {
        SSL_verify_mode => IO::Socket::SSL::SSL_VERIFY_PEER(),
        SSL_ca_file => '/ca.pem',
      },
      {},
    ],
    'none for an http Sentry';
};

done_testing;
