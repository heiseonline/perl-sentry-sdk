use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::DSN;

describe 'Sentry::DSN' => sub {
  my $dsn;

  before each => sub {
    $dsn = Sentry::DSN->parse(
      'http://ff21cbe6ddaf4314833eabd2075e38e3@localhost:9000/foo/bar/2');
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
    my $escaped = Sentry::DSN->parse('https://k%2By:s%3Ac+t@example.com/42');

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
      map { Sentry::DSN->parse($_)->to_public_string }
        'https://key:secret@example.com:9000/sentry/42',
      'https://key@example.com/42',
      'https://example.com/42'
      ],
      [
        'https://key@example.com:9000/sentry/42',
        'https://key@example.com/42',
        'https://example.com/42'
      ];
  };

  it 'path' => sub {
    is($dsn->path, '/foo/bar');

    $dsn = Sentry::DSN->parse('http://abc@localhost:9000/2');
    is($dsn->path, '');
  };

  it 'project_id' => sub {
    is($dsn->project_id, '2');
  };

  # Like sentry-python: the project id is the last path segment, the path
  # what comes before it. A trailing slash is tolerated.
  it 'reads path and project id from the same segments' => sub {
    is_deeply [
      map {
        my $parsed = Sentry::DSN->parse("https://key\@example.com$_");
        [$parsed->path, $parsed->project_id]
      } qw(/42 /42/ /sentry/42 /sentry/42/ /sentry42 /sentry/ /42/sentry),
      ''
      ],
      [
        ['',           42],
        ['',           42],
        ['/sentry',    42],
        ['/sentry',    42],
        ['/sentry42',  undef],
        ['/sentry',    undef],
        ['/42/sentry', undef],
        ['',           undef],
      ];
  };
};

runtests;
