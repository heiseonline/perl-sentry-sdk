use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Test::More;
use Sentry::Internal::URL;

sub parts($string) {
  my $url = Sentry::Internal::URL->parse($string);
  return {
    map { ($_ => $url->$_) } qw(scheme userinfo host port path query fragment),
  };
}

subtest 'parse' => sub {
  is_deeply parts('HTTPS://key:secret@Example.com:9000/a/b?x=1&y#top'), {
    scheme => 'HTTPS',
    userinfo => 'key:secret',
    host => 'Example.com',
    port => 9000,
    path => '/a/b',
    query => 'x=1&y',
    fragment => 'top',
  };

  is_deeply parts('/login?password=x'), {
    scheme => undef,
    userinfo => undef,
    host => undef,
    port => undef,
    path => '/login',
    query => 'password=x',
    fragment => undef,
  };

  is_deeply [map { parts($_)->{host} } 'http://[::1]:80/', 'http://[fe80::1]/'],
    ['[::1]', '[fe80::1]'],
    'IPv6';
  is_deeply [map { parts($_)->{port} } 'http://[::1]:80/', 'http://a:/'],
    [80, undef],
    'empty port';
  is_deeply
    [
      map { @{parts($_)}{qw(userinfo host port)} }
        'http://u:p@a.example:x/',
        'http://[::1/',
    ],
    ['u:p', 'a.example:x', undef, undef, '[::1', undef],
    'invalid host or port';
  is_deeply
    [
      map {
        @{parts($_)}{qw(userinfo host)}
      } 'https://api.example.com@evil.example/',
    ],
    ['api.example.com', 'evil.example'],
    'user info is no host';
  is_deeply [map { @{parts($_)}{qw(userinfo host)} } 'https://a@b@c.example/'],
    ['a@b', 'c.example'],
    'the last @ ends the user info';
};

subtest 'to_string' => sub {
  my @urls = (
    'https://key:secret@example.com:9000/a%20b/?x=%2F&y=+#f',
    '/relative?q',
    'http://[::1]:8080',
    'mailto:a@example.com',
    'http://u:p@a.example:x/',
  );
  is_deeply [map { Sentry::Internal::URL->parse($_)->to_string } @urls],
    \@urls,
    'unchanged';

  is(
    Sentry::Internal::URL->parse('https://k:s@example.com/p?q#f')->clone(
      userinfo => undef,
      fragment => undef,
    )->to_string,
    'https://example.com/p?q',
  );
};

subtest 'protocol and host_port' => sub {
  my $url = Sentry::Internal::URL->parse('HTTPS://example.com:9000/');
  is_deeply [$url->protocol, $url->host_port], ['https', 'example.com:9000'];
  is_deeply
    [map { Sentry::Internal::URL->parse($_)->host_port } '//a.example/', '/p'],
    ['a.example', undef];
};

subtest 'map_query_pairs' => sub {
  my $names = sub ($pair, $name) { "<$name>" };
  is_deeply
    [
      Sentry::Internal::URL->parse(
        '/?a=1&pass%77ord=x;b+c&&d=1=2;',
      )->map_query_pairs($names),
      Sentry::Internal::URL->parse('/p')->map_query_pairs($names),
      Sentry::Internal::URL->parse('/p?a=1')->map_query_pairs(sub ($pair, $) {
        $pair;
      }),
    ],
    ['<a>&<password>;<b c>&<>&<d>;<>', undef, 'a=1'];
};

subtest 'query_names' => sub {
  is_deeply
    [
      [
        Sentry::Internal::URL->parse(
          '/?a=1&pass%77ord=x;b+c&&d=1=2;',
        )->query_names,
      ],
      [Sentry::Internal::URL->parse('/p')->query_names],
    ],
    [['a', 'password', 'b c', '', 'd', ''], []];
};

subtest 'unescape' => sub {
  is Sentry::Internal::URL::unescape('a+b%21%zz'), 'a+b!%zz';
};

# One server however a URL names it
subtest 'origin' => sub {
  is_deeply
    [
      map { Sentry::Internal::URL->parse($_)->origin }
        'HTTPS://jane:pw@API.Example.com:443/a?b#c',
        'http://example.com:80',
        'https://[FE80::1]:8443/',
        'https://example.com:80/',
        '/relative',
    ],
    [
      'https://api.example.com',
      'http://example.com',
      'https://[fe80::1]:8443',
      'https://example.com:80',
      '',
    ];
};

done_testing;
