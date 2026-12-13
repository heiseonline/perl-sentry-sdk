use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Tracing::LegacyInsightsAttributes qw(
  legacy_insights_attributes
);

describe 'Sentry::Internal::Tracing::LegacyInsightsAttributes' => sub {
  my $legacy = sub ($attributes) {
    return { legacy_insights_attributes($attributes) };
  };

  it 'gives the HTTP status code as string' => sub {
    is_deeply
      $legacy->({
        'sentry.op' => 'http.client',
        'http.response.status_code' => 502,
      }),
      { 'sentry.status_code' => '502' };
  };

  it 'gives the collection of a database span as domain' => sub {
    is_deeply
      [
        map { $legacy->($_) }
          {
            'db.system.name' => 'mongodb',
            'db.collection.name' => 'Orders',
            'db.query.text' => '{"find":"Orders"}',
            'server.address' => 'mongo',
          },
          {
            'db.system.name' => 'elasticsearch',
            'db.collection.name' => ',a,b,',
          },
      ],
      [{ 'sentry.domain' => ',Orders,' }, { 'sentry.domain' => ',a,b,' }];
  };

  # Relay prefers them, as DBIx::Class names only the table of the result
  it 'prefers the tables of SQL queries, else the collection in lower case' => sub {
    is_deeply
      [
        map { $legacy->($_) }
          {
            'db.system.name' => 'sqlite',
            'db.collection.name' => 'posts',
            'db.query.text' => 'SELECT * FROM posts JOIN users ON ?',
          },
          { 'db.system.name' => 'sqlite', 'db.collection.name' => 'Users' },
      ],
      [
        { 'sentry.domain' => ',posts,users,' },
        { 'sentry.domain' => ',users,' },
      ];
  };

  it 'gives the tables of the query of a database span as domain' => sub {
    is_deeply
      $legacy->({
        'db.system.name' => 'mysql',
        'db.query.text' => 'SELECT o.id FROM orders o JOIN customers c ON c.id = o.customer_id',
        'server.address' => 'mysql',
      }),
      { 'sentry.domain' => ',customers,orders,' };
  };

  it 'gives no domain without collection or table' => sub {
    is_deeply
      [
        map { $legacy->($_) }
          { 'db.system.name' => 'mysql', 'db.query.text' => 'SELECT 1' },
          { 'db.system.name' => 'redis', 'db.query.text' => 'GET key' },
          { 'db.system.name' => 'mongodb', 'db.query.text' => '{"find":"x"}' },
          {
            'server.address' => 'example.com',
            'db.query.text' => 'SELECT * FROM t',
          },
      ],
      [{}, {}, {}, {}];
  };

  it 'gives nothing for other spans' => sub {
    is_deeply $legacy->({ 'sentry.op' => 'template.render' }), {};
  };
};

runtests;
