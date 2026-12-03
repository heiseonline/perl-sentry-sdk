use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'MongoDB (the official driver) not installed'
    if !eval { require MongoDB::MongoClient; 1 };
}

use Sentry::Client;
use Sentry::Integration::MongoDB;
use Sentry::Options;
use Sentry::Scope;
use Sentry::Tracing::Span;
use Tie::IxHash;

Sentry::Integration::MongoDB->new->setup_once(sub { });

# The driver's documents keep the order of their fields
sub doc (@pairs) {
  tie my %doc, 'Tie::IxHash', @pairs;
  return \%doc;
}

describe 'Sentry::Integration::MongoDB' => sub {
  my ($span, @events, $client);

  my $init = sub (%options) {
    Sentry::Scope->get_global_scope->set_client(
      Sentry::Client->new(_options => Sentry::Options->new(\%options)));
  };

  # What the driver sends to the callback for a command
  my $run = sub (
    $command,
    $outcome = 'command_succeeded',
    $name = (keys $command->%*)[0]
  ) {
    my %event = (
      databaseName => 'app',
      commandName  => $name,
      requestId    => 42,
      connectionId => 'db.example.com:27017',
    );
    my $callback = $client->monitoring_callback;
    $callback->({ %event, type => 'command_started', command => $command });
    $callback->({ %event, type => $outcome, durationSecs => 0.001 });
  };

  before each => sub {
    Sentry::Scope->_reset;
    $init->();
    $span = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($span);
    @events = ();
    $client = MongoDB::MongoClient->new(
      host                => 'mongodb://127.0.0.1:9',
      monitoring_callback => sub ($event) { push @events, $event->{type} },
    );
  };

  my $recorded = sub {
    return [
      map { [$_->op, $_->description, $_->data, $_->status, $_->origin] }
        $span->spans->@*
    ];
  };

  it 'records commands, without values by default' => sub {
    $run->(doc(
      find   => 'users',
      filter => doc(name => 'jane', age => { '$gt' => 30 }),
      limit  => 1,
      '$db'  => 'app',
      lsid   => { id => 'x' },
    ));

    is_deeply $recorded->(),
      [[
        'db',
        '{"find":"users","filter":{"name":"%s","age":"%s"},"limit":1,'
        . '"lsid":"%s"}',
        {
          'db.system.name' => 'mongodb',
          'db.driver.name' => 'MongoDB',
          'db.query.text'  => '{"find":"users","filter":{"name":"%s",'
          . '"age":"%s"},"limit":1,"lsid":"%s"}',
          'db.namespace'       => 'app',
          'db.operation.name'  => 'find',
          'db.collection.name' => 'users',
          'server.address'     => 'db.example.com',
          'server.port'        => 27017,
        },
        'ok',
        'auto.db.mongodb'
      ]];
  };

  it 'shows the fields of documents and pipelines' => sub {
    $run->(doc(
      insert    => 'users',
      documents => [doc(name => 'jane', password => 'secret')],
      ordered   => 1,
    ));
    $run->(doc(
      aggregate => 'users',
      pipeline  => [doc('$match' => doc(name => 'jane')), doc('$limit' => 5)],
      cursor    => {},
    ));
    $run->(doc(
      update  => 'users',
      updates => [doc(q => doc(name => 'jane'), u => doc(age => 31))],
    ));

    is_deeply [map { $_->description } $span->spans->@*],
      [
          '{"insert":"users","documents":[{"name":"%s","password":"%s"}],'
        . '"ordered":1}',
        '{"aggregate":"users","pipeline":[{"$match":{"name":"%s"}},'
        . '{"$limit":5}],"cursor":"%s"}',
        '{"update":"users","updates":"%s"}',
      ];
  };

  it 'leaves out the commands of the driver itself' => sub {
    $run->(doc(ismaster => 1, client => doc(driver => doc(name => 'x'))));
    $run->(doc(isMaster => 1));
    $run->(doc(hello    => 1));

    # Redacted by the driver
    $run->(doc(), 'command_succeeded', 'saslStart');
    $run->(doc(), 'command_succeeded', 'createUser');
    $run->(doc(find => 'users'));

    is_deeply [
      [map { $_->description } $span->spans->@*],
      [
        map { $_->{message} }
          Sentry::Scope->get_isolation_scope->breadcrumbs->@*
      ],
      ],
      [['createUser', '{"find":"users"}'], ['createUser', '{"find":"users"}']];
  };

  it 'names the collection only of commands on one' => sub {
    $run->(doc(ping        => 1));
    $run->(doc(aggregate   => 1, pipeline => [doc('$currentOp' => {})]));
    $run->(doc(endSessions => [doc(id => 'x')]));
    $run->(doc(getMore     => 123,     collection => 'users'));
    $run->(doc(killCursors => 'users', cursors    => [123]));
    $run->(doc(find        => '2024'));

    my %data = (
      'db.system.name' => 'mongodb',
      'db.driver.name' => 'MongoDB',
      'db.namespace'   => 'app',
      'server.address' => 'db.example.com',
      'server.port'    => 27017,
    );
    is_deeply [map { $_->data } $span->spans->@*],
      [
        {
          %data,
          'db.operation.name' => 'ping',
          'db.query.text'     => '{"ping":"%s"}'
        },
        {
          %data,
          'db.operation.name' => 'aggregate',
          'db.query.text' => '{"aggregate":1,"pipeline":[{"$currentOp":{}}]}'
        },
        {
          %data,
          'db.operation.name' => 'endSessions',
          'db.query.text'     => '{"endSessions":"%s"}'
        },
        {
          %data,
          'db.operation.name'  => 'getMore',
          'db.collection.name' => 'users',
          'db.query.text'      => '{"getMore":"%s","collection":"%s"}'
        },
        {
          %data,
          'db.operation.name'  => 'killCursors',
          'db.collection.name' => 'users',
          'db.query.text'      => '{"killCursors":"%s","cursors":"%s"}'
        },
        {
          %data,
          'db.operation.name'  => 'find',
          'db.collection.name' => '2024',
          'db.query.text'      => '{"find":"2024"}'
        },
      ];
  };

  it 'records values with send_default_pii' => sub {
    $init->(send_default_pii => 1);
    $run->(doc(find => 'users', filter => doc(name => 'jane')));

    is_deeply [map { $_->description } $span->spans->@*],
      ['{"find":"users","filter":{"name":"jane"}}'];
  };

  it 'marks failed commands' => sub {
    $run->(doc(find => 'users'), 'command_failed');

    is_deeply [map { $_->status } $span->spans->@*], ['internal_error'];
  };

  it 'adds breadcrumbs' => sub {
    $run->(doc(find => 'users'));

    is_deeply [map { [$_->{category}, $_->{message}] }
        Sentry::Scope->get_isolation_scope->breadcrumbs->@*],
      [['query', '{"find":"users"}']];
  };

  it 'passes the events on to the callback of the application' => sub {
    $run->(doc(find => 'users'));

    is_deeply [grep {/^command/} @events],
      ['command_started', 'command_succeeded'];
  };

  it 'is inactive when the client does not use it' => sub {
    $init->(default_integrations => 0);
    $run->(doc(find => 'users'));

    is_deeply [$recorded->(), [grep {/^command/} @events]],
      [[], ['command_started', 'command_succeeded']];
  };
};

runtests;
