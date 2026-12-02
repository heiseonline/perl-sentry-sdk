# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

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
      'https://key@example.com/42'
      ],
      ['https://key@example.com:9000/sentry/42', 'https://key@example.com/42'];
  };

  it 'path' => sub {
    is($dsn->path, '/foo/bar');

    $dsn = Sentry::DSN->parse('http://abc@localhost:9000/2');
    is($dsn->path, '');
  };

  it 'project_id' => sub {
    is($dsn->project_id, '2');
  };
};

runtests;
