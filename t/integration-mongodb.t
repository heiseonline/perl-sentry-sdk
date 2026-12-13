use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  plan skip_all => 'MongoDB (the official driver) not installed' if !eval {
    require MongoDB::MongoClient;
    1;
  };
}

use File::Spec ();
use Fixture::MongoDB;
use Local::Capture qw(capture);
use Local::Client qw(init_db_client);
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Integration::MongoDB;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Tie::IxHash;

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

Sentry::Integration::MongoDB->new->setup_once;

# Spans are sent to memory, as with Sentry::Test
sub client(%options) {
  init_db_client(
    traces_sample_rate => 1,
    transport => Sentry::Transport::Memory->new,
    %options,
  );
  return;
}

# The spans of the root, in the order they ended
sub children($root) {
  return grep {
    ($_->{parent_span_id} // '') eq $root->span_id
  } sent_spans()->@*;
}

# The driver's documents keep the order of their fields
sub doc(@pairs) {
  tie my %doc, 'Tie::IxHash', @pairs;
  return \%doc;
}

describe 'Sentry::Integration::MongoDB' => sub {
  my ($span, @events, $client);

  # What the driver sends to the callback for a command, the outcome from
  # Fixture::MongoDB: where query source sees the driver called
  my $run = sub (
    $command,
    $outcome = 'command_succeeded',
    $name = (keys $command->%*)[0],
  ) {
    my %event = (
      databaseName => 'app',
      commandName => $name,
      requestId => 42,
      connectionId => 'db.example.com:27017',
    );
    my $callback = $client->monitoring_callback;
    $callback->({ %event, type => 'command_started', command => $command });
    Fixture::MongoDB::report_outcome($callback, {
      %event,
      type => $outcome,
      durationSecs => 0.001,
    });
  };

  before each => sub {
    fresh_scopes();
    client();
    $span = start_root_span();
    @events = ();
    $client = MongoDB::MongoClient->new(
      host => 'mongodb://127.0.0.1:9',
      monitoring_callback => sub ($event) { push @events, $event->{type} },
    );
  };

  my $recorded = sub {
    return [
      map {
        [
          $_->{attributes}{'sentry.op'},
          $_->{name},
          attributes_of($_),
          $_->{status},
          $_->{attributes}{'sentry.origin'},
        ]
      } children($span),
    ];
  };

  it 'records commands, without values by default' => sub {
    $run->(
      doc(
        find => 'users',
        filter => doc(name => 'jane', age => { '$gt' => 30 }),
        limit => 1,
        '$db' => 'app',
        lsid => { id => 'x' },
      ),
    );

    is_deeply $recorded->(), [
      [
        'db',
        '{"find":"users","filter":{"name":"?","age":"?"},"limit":1,' .
          '"lsid":"?"}',
        {
          'db.system.name' => 'mongodb',
          'db.driver.name' => 'MongoDB',
          'db.query.text' =>
            '{"find":"users","filter":{"name":"?",' .
            '"age":"?"},"limit":1,"lsid":"?"}',
          'db.namespace' => 'app',
          'db.operation.name' => 'find',
          'db.collection.name' => 'users',
          'sentry.domain' => ',users,',
          'server.address' => 'db.example.com',
          'server.port' => 27017,
        },
        'ok',
        'auto.db.mongodb',
      ],
    ];
  };

  # Stages other than $match hold values, too: places, search terms
  it 'shows only the fields of every stage of a pipeline' => sub {
    $run->(
      doc(aggregate => 'places', pipeline => [
        doc('$geoNear' => doc(near => [9.73, 52.37], distanceField => 'd')),
        doc('$search' => doc(text => doc(query => 'jane', path => 'name'))),
        doc('$skip' => 10),
        doc('$limit' => 5),
      ]),
    );

    is_deeply [map { $_->{name} } children($span)],
      [
        '{"aggregate":"places","pipeline":[{"$geoNear":{"near":"?",' .
          '"distanceField":"?"}},{"$search":{"text":"?"}},{"$skip":10},' .
          '{"$limit":5}]}',
      ];
  };

  it 'shows the fields of documents and pipelines' => sub {
    $run->(
      doc(
        insert => 'users',
        documents => [doc(name => 'jane', password => 'secret')],
        ordered => 1,
      ),
    );
    $run->(
      doc(
        aggregate => 'users',
        pipeline => [doc('$match' => doc(name => 'jane')), doc('$limit' => 5)],
        cursor => {},
      ),
    );
    $run->(
      doc(update => 'users', updates => [
        doc(q => doc(name => 'jane'), u => doc(age => 31)),
      ]),
    );

    is_deeply [map { $_->{name} } children($span)],
      [
        '{"insert":"users","documents":[{"name":"?",' .
          '"password":"?"}],' .
          '"ordered":1}',
        '{"aggregate":"users","pipeline":[{"$match":{"name":"?"}},' .
          '{"$limit":5}],"cursor":"?"}',
        '{"update":"users","updates":"?"}',
      ];
  };

  it 'leaves out the commands of the driver itself' => sub {
    $run->(doc(ismaster => 1, client => doc(driver => doc(name => 'x'))));
    $run->(doc(isMaster => 1));
    $run->(doc(hello => 1));

    # Redacted by the driver
    $run->(doc(), 'command_succeeded', 'saslStart');
    $run->(doc(), 'command_succeeded', 'createUser');
    $run->(doc(find => 'users'));

    is_deeply
      [
        [map { $_->{name} } children($span)],
        [
          map {
            $_->{message}
          } Sentry::Scope->get_isolation_scope->breadcrumbs->@*,
        ],
      ],
      [
        ['createUser app', '{"find":"users"}'],
        ['createUser app', '{"find":"users"}'],
      ];
  };

  it 'names the collection only of commands on one' => sub {
    $run->(doc(ping => 1));
    $run->(doc(aggregate => 1, pipeline => [doc('$currentOp' => {})]));
    $run->(doc(endSessions => [doc(id => 'x')]));
    $run->(doc(getMore => 123, collection => 'users'));
    $run->(doc(killCursors => 'users', cursors => [123]));
    $run->(doc(find => '2024'));

    my %data = (
      'db.system.name' => 'mongodb',
      'db.driver.name' => 'MongoDB',
      'db.namespace' => 'app',
      'server.address' => 'db.example.com',
      'server.port' => 27017,
    );
    is_deeply [map { attributes_of($_) } children($span)],
      [
        {
          %data,
          'db.operation.name' => 'ping',
          'db.query.text' => '{"ping":"?"}',
        },
        {
          %data,
          'db.operation.name' => 'aggregate',
          'db.query.text' => '{"aggregate":1,"pipeline":[{"$currentOp":"?"}]}',
        },
        {
          %data,
          'db.operation.name' => 'endSessions',
          'db.query.text' => '{"endSessions":"?"}',
        },
        {
          %data,
          'db.operation.name' => 'getMore',
          'db.collection.name' => 'users',
          'sentry.domain' => ',users,',
          'db.query.text' => '{"getMore":"?","collection":"?"}',
        },
        {
          %data,
          'db.operation.name' => 'killCursors',
          'db.collection.name' => 'users',
          'sentry.domain' => ',users,',
          'db.query.text' => '{"killCursors":"?","cursors":"?"}',
        },
        {
          %data,
          'db.operation.name' => 'find',
          'db.collection.name' => '2024',
          'sentry.domain' => ',2024,',
          'db.query.text' => '{"find":"2024"}',
        },
      ];
  };

  # https://develop.sentry.dev/sdk/telemetry/traces/modules/queries/
  it 'records values with send_default_pii, not in names' => sub {
    client(send_default_pii => 1);
    $run->(doc(find => 'users', filter => doc(name => 'jane')));

    is_deeply
      [map { [$_->{name}, $_->{attributes}{'db.query.text'}] } children($span)],
      [
        [
          '{"find":"users","filter":{"name":"?"}}',
          '{"find":"users","filter":{"name":"jane"}}',
        ],
      ];
  };

  # Spec: foundations/data-scrubbing/#parameterization-in-the-sdk:
  # the parameterized command is never scrubbed, the one with values is
  it 'leaves the parameterized command as it is' => sub {
    my $texts = sub ($pii) {
      client(send_default_pii => $pii);
      $run->(doc(find => 'users', filter => doc(password_hash => 'x')));
      my $last = (children($span))[-1];
      return [$last->{name}, $last->{attributes}{q{db.query.text}}];
    };

    is_deeply [$texts->(0), $texts->(1)],
      [
        [('{"find":"users","filter":{"password_hash":"?"}}') x 2],
        [
          '{"find":"users","filter":{"password_hash":"?"}}',
          '{"find":"users","filter":{"password_hash":"[Filtered]"}}',
        ],
      ];
  };

  it 'names the code of slow commands' => sub {
    client(enable_db_query_source => 1, db_query_source_threshold_ms => 0);
    $run->(doc(find => 'users'));

    my %data = attributes_of((children($span))[0])->%*;
    my %code = map { ($_ => $data{$_}) } grep { /^code\./ } keys %data;
    is_deeply \%code, {
      'code.file.path' => File::Spec->abs2rel($INC{'Fixture/MongoDB.pm'}),
      'code.line.number' => 10,
      'code.function.name' => 'Fixture::MongoDB::report_outcome',
    };
  };

  # As everywhere in the SDK: credentials are no personal data
  it 'filters credentials also with send_default_pii' => sub {
    client(send_default_pii => 1);
    $run->(
      doc(insert => 'users', documents => [
        doc(
          name => 'jane',
          password => 'secret',
          profile => doc(api_key => { id => 1 }, city => 'Hanover'),
        ),
      ]),
    );

    is_deeply [map { $_->{attributes}{'db.query.text'} } children($span)],
      [
        '{"insert":"users","documents":[{"name":"jane",' .
          '"password":"[Filtered]","profile":{"api_key":"[Filtered]",' .
          '"city":"Hanover"}}]}',
      ];
  };

  # "key" is a credential in data, but the syntax of commands
  it 'filters credentials in data only' => sub {
    my @names;
    for my $pii (0, 1) {
      client(send_default_pii => $pii);
      $run->(
        doc(createIndexes => 'users', indexes => [
          doc(key => doc(email => 1), name => 'email_1'),
        ]),
      );
      $run->(
        doc(distinct => 'users', key => 'email', query => doc(key => 'k')),
      );
      push @names, map { $_->{attributes}{'db.query.text'} } children($span);
    }

    is_deeply \@names, [
      '{"createIndexes":"users","indexes":[{"key":{"email":1},' .
        '"name":"email_1"}]}',
      '{"distinct":"?","key":"?","query":{"key":"?"}}',
      '{"createIndexes":"users","indexes":[{"key":{"email":1},' .
        '"name":"email_1"}]}',
      '{"distinct":"users","key":"email","query":{"key":"[Filtered]"}}',
    ];
  };

  # E.g. a bulk insert of big documents
  it 'limits the values shown with send_default_pii' => sub {
    client(send_default_pii => 1, max_value_length => 5);
    my $deep = 'bottom';
    $deep = doc(level => $deep) for 1 .. 11;
    $run->(
      doc(insert => 'users', documents => [
        map { doc(n => $_, text => 'long text') } 1 .. 101,
      ]),
    );
    $run->(doc(insert => 'users', documents => [$deep]));
    $run->(
      doc(insert => 'users', documents => [
        map { doc(map { ("f$_" => $_) } 1 .. 100) } 1 .. 20,
      ]),
    );

    my $fields = sub ($n) { join ',', map { qq("f$_":$_) } 1 .. $n };
    my $nested_shown = '"[Object]"';
    $nested_shown = "{\"level\":$nested_shown}" for 1 .. 9;

    # 1000 values: 9 documents of 1 + 100 fields, 1 + 90
    is_deeply [map { $_->{attributes}{'db.query.text'} } children($span)],
      [
        '{"insert":"users","documents":[' .
          join(',', map { qq({"n":$_,"text":"lo..."}) } 1 .. 100) .
          ',"[MaxProperties ~]"]}',
        qq({"insert":"users","documents":[$nested_shown]}),
        '{"insert":"users","documents":[' .
          join(
            ',',
            (map { '{' . $fields->(100) . '}' } 1 .. 9),
            '{' . $fields->(90) . ',"...":"[MaxProperties ~]"}',
          ) .
          ',"[MaxProperties ~]"]}',
      ];
  };

  it 'marks failed commands' => sub {
    $run->(doc(find => 'users'), 'command_failed');

    is_deeply [map { $_->{status} } children($span)], ['error'];
  };

  # Sentry shows breadcrumbs of category query as SQL, reformatted with
  # sqlparse, which mangles JSON
  it 'adds breadcrumbs of category mongodb' => sub {
    my $clock = Sentry::Test::Clock->freeze(EPOCH);
    $run->(doc(find => 'users'));

    is_deeply breadcrumbs(), [
      {
        timestamp => EPOCH,
        type => 'query',
        category => 'mongodb',
        message => '{"find":"users"}',
        data => {
          'db.system.name' => 'mongodb',
          'db.driver.name' => 'MongoDB',
          'db.namespace' => 'app',
          'db.collection.name' => 'users',
          'db.operation.name' => 'find',
          'db.query.text' => '{"find":"users"}',
          'server.address' => 'db.example.com',
          'server.port' => 27017,
        },
      },
    ];
  };

  it 'passes the events on to the callback of the application' => sub {
    $run->(doc(find => 'users'));

    is_deeply [grep { /^command/ } @events],
      ['command_started', 'command_succeeded'];
  };

  it 'is inactive when the client does not use it' => sub {
    client(default_integrations => 0);
    $run->(doc(find => 'users'));

    is_deeply [$recorded->(), [grep { /^command/ } @events]],
      [[], ['command_started', 'command_succeeded']];
  };
};

# A client still alive at exit reports its topology closing from its
# DEMOLISH, in global destruction: by then perl may have destroyed the
# SDK's objects already. Perl destroys objects in an order that varies with
# the hash seed: of many clients, under several seeds, some come after the
# SDK's.
describe 'A client destroyed at the exit of the program' => sub {
  it 'leaves stderr empty' => sub {
    my $program = <<'PERL';
use Local::Client qw(init_db_client);
use MongoDB::MongoClient;
use Sentry::Integration::MongoDB;
use Sentry::Transport::Memory;
Sentry::Integration::MongoDB->new->setup_once;
init_db_client(transport => Sentry::Transport::Memory->new);
our @clients
  = map { MongoDB::MongoClient->new(host => 'mongodb://127.0.0.1:9') } 1 .. 200;
PERL
    my @stderr = map {
      local @ENV{qw(PERL_HASH_SEED PERL_PERTURB_KEYS)} = ($_, 0);
      my (undef, $stderr) = capture {
        system $^X, (map { "-I$_" } grep { !ref } @INC), '-e', $program;
      };
      $stderr;
    } 0 .. 2;

    is_deeply \@stderr, ['', '', ''];
  };
};

runtests;
