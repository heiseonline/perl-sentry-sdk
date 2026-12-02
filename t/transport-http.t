use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Sentry::DSN;
use Sentry::Transport::Http;
use Test::Spec;

sub sentry_url ($dsn) {
  return Sentry::Transport::Http->new(dsn => Sentry::DSN->parse($dsn))
    ->_sentry_url;
}

describe 'Sentry::Transport::Http' => sub {
  describe '_sentry_url' => sub {
    it 'builds the API URL' => sub {
      is sentry_url('https://key@sentry.example.com/42'),
        'https://sentry.example.com/api/42';
    };

    it 'keeps the path prefix of the DSN' => sub {
      is sentry_url('https://key@example.com:9000/sentry/42'),
        'https://example.com:9000/sentry/api/42';
    };
  };
};

runtests;
