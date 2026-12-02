use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use DBI;
use Sentry::Client;
use Sentry::Hub;
use Sentry::Integration::DBI;
use Sentry::Tracing::Span;
use Test::Spec;

my $hub = Sentry::Hub->new(client => Sentry::Client->new);
Sentry::Integration::DBI->new->setup_once(sub { }, sub {$hub});

describe 'Sentry::Integration::DBI' => sub {
  my $dbh;
  my $span;

  before each => sub {
    $hub->get_current_scope->clear_breadcrumbs;
    $span = Sentry::Tracing::Span->new;
    $hub->get_current_scope->set_span($span);

    $dbh = DBI->connect('dbi:SQLite::memory:', '', '', { RaiseError => 1 });
    $dbh->do('CREATE TABLE users (name TEXT, password TEXT)');
  };

  my $execute = sub {
    $dbh->prepare('INSERT INTO users VALUES (?, ?)')
      ->execute('jane', 'secret');
    my ($crumb)
      = grep { $_->{category} eq 'execute' }
      $hub->get_current_scope->breadcrumbs->@*;
    my ($child)
      = grep { $_->op eq 'sql.query' && $_->description =~ /INSERT/ }
      $span->spans->@*;
    return [$crumb->{data}, $child->data];
  };

  it 'records statements without bind values by default' => sub {
    is_deeply $execute->(),
      [{ sql => 'INSERT INTO users VALUES (?, ?)' }, undef];
  };

  it 'records bind values with record_sql_params' => sub {
    local $hub->client->_options->{record_sql_params} = 1;

    is_deeply $execute->(),
      [
        {
          sql  => 'INSERT INTO users VALUES (?, ?)',
          args => ['jane', 'secret']
        },
        { args => ['jane', 'secret'] }
      ];
  };
};

runtests;
