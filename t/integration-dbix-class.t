use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'DBIx::Class not installed'
    if !eval { require DBIx::Class::Core; require DBIx::Class::Schema; 1 };
}

use DBI;
use Sentry::Client;
use Sentry::Integration::DBI;
use Sentry::Integration::DBIxClass;
use Sentry::Scope;
use Sentry::Tracing::Span;

## no critic (Modules::ProhibitMultiplePackages)
{

  package Local::Schema::Result::User;
  use parent -norequire, 'DBIx::Class::Core';
  __PACKAGE__->table('users');
  __PACKAGE__->add_columns(
    id   => { data_type => 'integer', is_auto_increment => 1 },
    name => { data_type => 'text' },
  );
  __PACKAGE__->set_primary_key('id');
  __PACKAGE__->has_many(posts => 'Local::Schema::Result::Post', 'user_id');

  package Local::Schema::Result::Post;
  use parent -norequire, 'DBIx::Class::Core';
  __PACKAGE__->table('posts');
  __PACKAGE__->add_columns(qw(id user_id title));
  __PACKAGE__->set_primary_key('id');
  __PACKAGE__->belongs_to(user => 'Local::Schema::Result::User', 'user_id');

  package Local::Schema;
  use parent -norequire, 'DBIx::Class::Schema';
  __PACKAGE__->register_class(User => 'Local::Schema::Result::User');
  __PACKAGE__->register_class(Post => 'Local::Schema::Result::Post');
}
## use critic

$_->new->setup_once(sub { })
  for qw(Sentry::Integration::DBI Sentry::Integration::DBIxClass);

describe 'Sentry::Integration::DBIxClass' => sub {
  my ($schema, $span);

  before each => sub {
    $schema = Local::Schema->connect('dbi:SQLite::memory:');
    $schema->storage->dbh_do(
      sub ($storage, $dbh) {
        $dbh->do('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)');
        $dbh->do('CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INT,'
            . ' title TEXT)');
      }
    );

    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new);
    $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
  };

  my $recorded = sub {
    return [
      map {
        my %data = $_->data->%*;
        [
          $_->origin,
          $_->description =~ s/\s.*//sr,
          {
            map { ($_ => $data{$_}) } grep {/^db\.(?:dbix|coll)/} keys %data
          }
        ]
      } $span->spans->@*
    ];
  };

  it 'names the result source of statements' => sub {
    my $users = $schema->resultset('User');
    my $user  = $users->create({ name => 'jane' });
    my @found = $users->search({ name => 'jane' })->all;
    $user->update({ name => 'john' });
    $schema->resultset('Post')
      ->search({ 'user.name' => 'john' }, { join => 'user' })
      ->all;
    $user->delete;

    my $users_source
      = { 'db.dbix_class.source' => 'User', 'db.collection.name' => 'users' };
    my $posts_source
      = { 'db.dbix_class.source' => 'Post', 'db.collection.name' => 'posts' };
    is_deeply $recorded->(), [
      ['auto.db.dbix_class', 'INSERT', $users_source],
      ['auto.db.dbix_class', 'SELECT', $users_source],
      ['auto.db.dbix_class', 'UPDATE', $users_source],
      ['auto.db.dbix_class', 'SELECT', $posts_source],
      ['auto.db.dbix_class', 'DELETE', $users_source],

      # The cascading delete of has_many looks for posts
      ['auto.db.dbix_class', 'SELECT', $posts_source],
    ];
  };

  it 'names the source of bulk inserts' => sub {
    $schema->resultset('User')->populate([['name'], ['jane'], ['john']]);

    is_deeply [map { $_->[2]{'db.dbix_class.source'} } $recorded->()->@*],
      ['User', 'User'];
  };

  it 'leaves statements run by DBI alone' => sub {
    $schema->storage->dbh_do(
      sub ($storage, $dbh) {
        $dbh->do('DELETE FROM users');
      }
    );

    is_deeply $recorded->(), [['auto.db.dbi', 'DELETE', {}]];
  };
};

runtests;
