use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::DSN;
use Local::Result qw(is_result);
use Sentry::Result;

describe 'Sentry::DSN' => sub {
  my $dsn;

  before each => sub {
    $dsn
      = Sentry::DSN->parse(
        'http://ff21cbe6ddaf4314833eabd2075e38e3@localhost:9000/foo/bar/2')
      ->value;
  };

  it 'protocol' => sub {
    is($dsn->protocol, 'http');
  };

  it 'user' => sub {
    is($dsn->user, 'ff21cbe6ddaf4314833eabd2075e38e3');
  };

  it 'pass' => sub {
    is($dsn->pass, undef);
  };

  it 'decodes user and pass' => sub {
    my $escaped
      = Sentry::DSN->parse('https://k%2By:s%3Ac+t@example.com/42')->value;

    is_deeply [$escaped->user, $escaped->pass], ['k+y', 's:c+t'];
  };

  it 'host' => sub {
    is($dsn->host, 'localhost');
  };

  it 'port' => sub {
    is($dsn->port, '9000');
  };

  it 'to_public_string() leaves out the secret' => sub {
    is_deeply [
      map { Sentry::DSN->parse($_)->value->to_public_string }
        'https://key:secret@example.com:9000/sentry/42',
      'https://key@example.com/42'
      ],
      ['https://key@example.com:9000/sentry/42', 'https://key@example.com/42'];
  };

  it 'path' => sub {
    is($dsn->path, '/foo/bar');

    $dsn = Sentry::DSN->parse('http://abc@localhost:9000/2')->value;
    is($dsn->path, '');
  };

  it 'project_id' => sub {
    is($dsn->project_id, '2');
  };

  # The project id is the last path segment, the path what comes before
  # it. A trailing slash is tolerated.
  it 'reads path and project id from the same segments' => sub {
    is_deeply [
      map {
        my $parsed = Sentry::DSN->parse("https://key\@example.com$_")->value;
        [$parsed->path, $parsed->project_id]
      } qw(/42 /42/ /sentry/42 /sentry/42/)
      ],
      [['', 42], ['', 42], ['/sentry', 42], ['/sentry', 42]];
  };

  it 'tells why a string is no DSN' => sub {
    my %reason = (
      'https://key@example.com'           => Sentry::DSN::NO_PROJECT_ID,
      'https://key@example.com/sentry42'  => Sentry::DSN::NO_PROJECT_ID,
      'https://key@example.com/sentry/'   => Sentry::DSN::NO_PROJECT_ID,
      'https://key@example.com/42/sentry' => Sentry::DSN::NO_PROJECT_ID,
      'https://example.com/42'            => Sentry::DSN::NO_PUBLIC_KEY,
      'https://:secret@example.com/42'    => Sentry::DSN::NO_PUBLIC_KEY,
      'https://key@/42'                   => Sentry::DSN::NO_HOST,
      'ftp://key@example.com/42'          => Sentry::DSN::NOT_HTTP,
      'key@example.com/42'                => Sentry::DSN::NOT_HTTP,
      'no dsn'                            => Sentry::DSN::NOT_HTTP,
      ''                                  => Sentry::DSN::NOT_HTTP,
    );
    my @strings = sort keys %reason;

    is_result [map { Sentry::DSN->parse($_) } @strings, undef],
      [map { Sentry::Result->fail($_) }
        (@reason{@strings}, Sentry::DSN::NOT_HTTP)];
  };

  it 'knows the endpoints of its project' => sub {
    my %endpoint = (
      'http://localhost:9000/foo/bar/api/2/envelope/'   => 1,
      'http://LOCALHOST:9000/foo/bar/api/2/store/?x=1'  => 1,
      'http://localhost:9000/foo/bar/api/2/minidump/'   => 1,
      'https://localhost:9000/foo/bar/api/2/envelope/'  => 1,
      'http://localhost/foo/bar/api/2/envelope/'        => 0,
      'http://localhost:9001/foo/bar/api/2/envelope/'   => 0,
      'http://example.com:9000/foo/bar/api/2/envelope/' => 0,
      'http://localhost:9000/foo/bar/api/23/envelope/'  => 0,
      'http://localhost:9000/api/2/envelope/'           => 0,
      'http://localhost:9000/foo/bar/2'                 => 0,
      'http://localhost:9000/foo/bar/healthz'           => 0,
      '/foo/bar/api/2/envelope/'                        => 0,
    );
    my @urls = sort keys %endpoint;

    is_deeply [map { $dsn->is_endpoint($_) } @urls],
      [map { !!$_ } @endpoint{@urls}];
  };

  it 'knows the endpoints without port by the default port of the protocol' =>
    sub {
      my $default
      = Sentry::DSN->parse('https://key@o1.ingest.sentry.io/42')->value;
      is_deeply [
        map { $default->is_endpoint($_) }
        'https://o1.ingest.sentry.io:443/api/42/envelope/',
        'https://o1.ingest.sentry.io/api/42/envelope/',
        'http://o1.ingest.sentry.io/api/42/envelope/',
      ],
      [!!1, !!1, !!0];
    };

  it 'knows hosts of loopback and private networks' => sub {
    # host => [on a private network, on loopback]
    my %expected = (
      'sentry.example.com' => [0, 0],
      'localhost:9000'     => [1, 1],
      'LocalHost'          => [1, 1],
      '127.0.0.1'          => [1, 1],
      '127.1.2.3'          => [1, 1],
      '[::1]'              => [1, 1],
      '[::ffff:127.0.0.1]' => [1, 1],
      '10.1.2.3'           => [1, 0],
      '172.16.0.1'         => [1, 0],
      '172.31.255.255'     => [1, 0],
      '172.32.0.1'         => [0, 0],
      '192.168.1.1'        => [1, 0],
      '192.169.1.1'        => [0, 0],
      '11.0.0.1'           => [0, 0],
      '[fd12:3456::1]'     => [1, 0],
      '[fe80::1]:9000'     => [1, 0],
      '[fe80::1%25eth0]'   => [1, 0],
      '[::ffff:10.0.0.1]'  => [1, 0],
      '[::ffff:a00:1]'     => [1, 0],
      '[::ffff:11.0.0.1]'  => [0, 0],
      '169.254.169.254'    => [1, 0],
      '169.255.0.1'        => [0, 0],
      '[2001:db8::1]'      => [0, 0],
      '10.example.com'     => [0, 0],
      '127.example.com'    => [0, 0],
    );
    my @hosts = sort keys %expected;

    is_deeply [
      map {
        my $dsn = Sentry::DSN->parse("http://k\@$_/1")->value;
        [$dsn->is_on_private_network, $dsn->is_on_loopback]
      } @hosts
      ],
      [map { [map { !!$_ } $_->@*] } @expected{@hosts}];
  };
};

runtests;
