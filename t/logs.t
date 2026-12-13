use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture                  qw(stderr_of);
use Local::Recorded                 qw(discards);
use Local::Scopes                   qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::Envelope;
use Sentry::Envelope::Item;
use Sentry::Internal::DataCategory ();
use Sentry::Internal::ItemType;
use Sentry::Internal::JSON qw(decode_json encode_json false true);
use JSON::PP               ();
use POSIX                  ();
use Sentry::SDK;
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Sentry::Instrumentation::Web::Request;
use Sentry::Instrumentation::Web::RequestData;
use Sentry::Instrumentation::Web::RequestData::Env;
use Sys::Hostname qw(hostname);

my $transport;

sub init (%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({
    transport             => $transport,
    release               => '1.0',
    auto_session_tracking => 0,
    %options
  });
  return;
}

use constant EPOCH => 1_767_225_600;    # 2026-01-01T00:00:00Z

# The logs of each envelope as Sentry gets them
sub sent_batches () {
  return [
    map {
      my $envelope = $_;
      [map { decode_json(encode_json($_->payload))->{items}->@* }
        grep { $_->type eq 'log' } $envelope->items->@*]
    } $transport->envelopes->@*
  ];
}

sub sent_logs () {
  Sentry::SDK->flush;
  return [map { $_->@* } sent_batches->@*];
}

sub attributes (%attributes) {
  my %defaults = (
    'sentry.sdk.name'     => 'sentry.perl',
    'sentry.sdk.version'  => "$Sentry::SDK::VERSION",
    'sentry.environment'  => 'production',
    'sentry.release'      => '1.0',
    'server.address'      => hostname(),
    'sentry.is_localhost' => { type => 'boolean', value => false },
  );
  my %all = (%defaults, %attributes);
  return {
    map {
      my $value = $all{$_};
      (   $_ => ref $value eq 'HASH'
        ? $value
        : { type => 'string', value => $value })
    } grep { defined $all{$_} } keys %all
  };
}

sub trace_id () {
  return
    Sentry::Scope->get_isolation_scope->propagation_context->trace_id
    ->to_string;
}

describe 'Sentry::SDK->logger' => sub {
  my $clock;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    fresh_scopes();
    init();
  };

  after each => sub { $clock->unfreeze };

  it 'sends logs with the trace and the default attributes' => sub {
    Sentry::SDK->logger->info('Cache warmed up');

    is_deeply sent_logs,
      [{
        timestamp       => EPOCH,
        level           => 'info',
        severity_number => 9,
        body            => 'Cache warmed up',
        trace_id        => trace_id,
        attributes      => attributes(),
      }];
  };

  it
    'formats templates and sends template, parameters and typed attributes' =>
    sub {
      Sentry::SDK->logger->warn(
        'Order %s of %s failed',
        [42, 'jane'],
        {
          ratio   => 0.5,
          flag    => \1,
          ids     => [1, 2],
          mixed   => [1, 'a'],
          nested  => { a => 1 },
          missing => undef,
          text    => '42',
          float   => 1.0,
          huge    => 18446744073709551615,
          native  => !!1,
        }
      );

      is_deeply sent_logs,
      [{
        timestamp       => EPOCH,
        level           => 'warn',
        severity_number => 13,
        body            => 'Order 42 of jane failed',
        trace_id        => trace_id,
        attributes      => attributes(
          'sentry.message.template'    => 'Order %s of %s failed',
          'sentry.message.parameter.0' => { type => 'integer', value => 42 },
          'sentry.message.parameter.1' => 'jane',
          ratio  => { type => 'double',  value => 0.5 },
          flag   => { type => 'boolean', value => true },
          ids    => { type => 'array',   value => [1, 2] },
          mixed  => '[1,"a"]',
          nested => '{"a":1}',
          text   => '42',
          float  => { type => 'double', value => 1 },
          huge   => '18446744073709551615',
          native => $] >= 5.036 ? { type => 'boolean', value => true } : '1',
        ),
      }];
    };

  it 'has a method per level' => sub {
    Sentry::SDK->logger->$_($_) for qw(trace debug info warn error fatal);

    is_deeply [map { [$_->@{qw(level severity_number body)}] } sent_logs->@*],
      [
        [trace => 1,  'trace'],
        [debug => 5,  'debug'],
        [info  => 9,  'info'],
        [warn  => 13, 'warn'],
        [error => 17, 'error'],
        [fatal => 21, 'fatal'],
      ];
  };

  it 'links logs to the active span' => sub {
    init(traces_sample_rate => 1);
    my $transaction = Sentry::SDK->with_scope(sub ($scope) {
      my $span = Sentry::SDK->start_span({ name => 'job' });
      Sentry::SDK->logger->info('in the job');
      return $span;
    });
    my ($log) = sent_logs->@*;

    is_deeply [$log->{trace_id}, $log->{span_id}],
      ["@{[ $transaction->trace_id ]}", "@{[ $transaction->span_id ]}"];
  };

  # Spec: foundations/client/data-collection/#user-set-data-and-scrubbing
  it 'sends the user the application set, whatever send_default_pii says' =>
    sub {
      Sentry::SDK->set_user(
        { id => 7, username => 'jane', email => 'jane@example.com' });
      Sentry::SDK->logger->info('without');
      my @logs = sent_logs->@*;
      init(send_default_pii => 1);
      Sentry::SDK->logger->info('with');
      push @logs, sent_logs->@*;
      my $user = attributes(
        'user.id'    => '7',
        'user.name'  => 'jane',
        'user.email' => 'jane@example.com',
      );

      is_deeply [map { $_->{attributes} } @logs], [$user, $user];
    };

  # Spec: foundations/state-management/scopes/attributes/#scope-precedence
  it 'gets the attributes of the scopes, those given with it first' => sub {
    Sentry::SDK->get_global_scope->set_attributes({
      'app.a'          => 'global',
      'app.b'          => 'global',
      'app.c'          => 'global',
      'app.d'          => 'global',
      'server.address' => 'web-1',
    });
    Sentry::SDK->set_attributes({
      'app.b' => 'isolation',
      'app.c' => 'isolation',
      'app.d' => 'isolation'
    });
    Sentry::SDK->with_scope(sub ($scope) {
      $scope->set_attributes({
        'app.c'    => 'current',
        'app.d'    => 'current',
        'app.size' => { value => 2, unit => 'kibibyte' },
      });
      Sentry::SDK->logger->info('Scoped', { 'app.d' => 'log' });
    });
    Sentry::SDK->logger->info('Outside');

    is_deeply [map { $_->{attributes} } sent_logs->@*],
      [
        attributes(
          'app.a'    => 'global',
          'app.b'    => 'isolation',
          'app.c'    => 'current',
          'app.d'    => 'log',
          'app.size' => { type => 'integer', value => 2, unit => 'kibibyte' },
          'server.address' => 'web-1',
        ),
        attributes(
          'app.a'          => 'global',
          'app.b'          => 'isolation',
          'app.c'          => 'isolation',
          'app.d'          => 'isolation',
          'server.address' => 'web-1',
        ),
      ];
  };

  # Spec: telemetry/logs/#default-attributes
  it 'tells whether the request being served is from localhost' => sub {
    my $served = sub ($address) {
      Sentry::Scope->get_isolation_scope->start_unit_of_work(
        request => Sentry::Instrumentation::Web::Request->new(
          data => Sentry::Instrumentation::Web::RequestData::Env->new(
            environment =>
              { HTTP_HOST => 'example.com', REMOTE_ADDR => $address }
          )
        )
      );
      Sentry::SDK->logger->info('Served');
    };
    $served->('127.0.0.1');
    $served->('192.0.2.1');

    is_deeply [map { $_->{attributes}{'sentry.is_localhost'} } sent_logs->@*],
      [
        { type => 'boolean', value => true },
        { type => 'boolean', value => false }
      ];
  };

  it 'passes the attributes of the scopes to before_send_log as set' => sub {
    my $seen;
    init(before_send_log => sub ($log, $hint) { $seen = $log; $log });
    Sentry::SDK->set_attributes(
      { 'app.size' => { value => 2, unit => 'kibibyte' } });
    Sentry::SDK->logger->info('Hooked');
    sent_logs;

    is_deeply $seen->{attributes}{'app.size'},
      { value => 2, unit => 'kibibyte' };
  };

  # Spec: foundations/client/data-collection/#user-set-data-and-scrubbing
  it 'sends the given attributes as they are, also to before_send_log' =>
    sub {
      my @seen;
      init(
        denylist        => ['customer_id'],
        before_send_log => sub ($log, $hint) {
          push @seen, $log->{attributes};
          return $log;
        }
      );
      my %given = (password => 'hunter2', customer_id => 7, user => 'jane');
      Sentry::SDK->logger->info('Logged in', {%given});
      my $defaults = attributes();

      is_deeply [sent_logs->[0]{attributes}, $seen[0]],
      [
        attributes(%given, customer_id => { type => 'integer', value => 7 }),
        {
          (map { ($_ => $defaults->{$_}{value}) } keys $defaults->%*), %given,
        },
      ];
    };

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing
  it 'sends the body, template and parameters as the application gave them' =>
    sub {
      Sentry::SDK->logger->warn(
        'GET https://example.com/?token=%s for %s failed',
        ['abc', 'https://jane:pw@example.com/?token=t']
      );
      Sentry::SDK->logger->info('Sent Authorization: Bearer abc123');

      is_deeply sent_logs,
      [
        {
          timestamp       => EPOCH,
          level           => 'warn',
          severity_number => 13,
          body            => 'GET https://example.com/?token=abc for '
          . 'https://jane:pw@example.com/?token=t failed',
          trace_id   => trace_id,
          attributes => attributes(
            'sentry.message.template' =>
            'GET https://example.com/?token=%s for %s failed',
            'sentry.message.parameter.0' => 'abc',
            'sentry.message.parameter.1' =>
            'https://jane:pw@example.com/?token=t',
          ),
        },
        {
          timestamp       => EPOCH,
          level           => 'info',
          severity_number => 9,
          body            => 'Sent Authorization: Bearer abc123',
          trace_id        => trace_id,
          attributes      => attributes(),
        },
      ];
    };

  it 'sends objects among the parameters as their string' => sub {

    package My::Url {
      use overload '""' => sub { $_[0]{url} }, fallback => 1;
    }
    my $url = bless { url => 'https://jane:pw@example.com/' }, 'My::Url';
    Sentry::SDK->logger->info('Fetched %s', [$url],
      { endpoint => $url, flag => JSON::PP::true });

    is_deeply sent_logs->[0]{attributes},
      attributes(
        'sentry.message.template'    => 'Fetched %s',
        'sentry.message.parameter.0' => 'https://jane:pw@example.com/',
        endpoint                     => 'https://jane:pw@example.com/',
        flag                         => { type => 'boolean', value => true },
      );
  };

  # Relay rejects a log beyond its size limit whole; max_value_length is
  # for events
  it 'cuts strings of attributes after 100,000 characters' => sub {
    init(max_value_length => 5);
    my $long = 'x' x 100_001;
    Sentry::SDK->logger->info('%s', ['abcdefgh'],
      { text => $long, list => [$long] });

    is_deeply sent_logs->[0]{attributes},
      attributes(
        'sentry.message.template'    => '%s',
        'sentry.message.parameter.0' => 'abcdefgh',
        text                         => 'x' x 99_997 . '...',
        list => { type => 'array', value => ['x' x 99_997 . '...'] },
      );
  };

  it 'drops attributes that are no hash' => sub {
    Sentry::Scope->get_current_scope->capture_log(
      { level => 'info', body => 'Listed', attributes => [1, 2] });

    is_deeply sent_logs->[0]{attributes}, attributes();
  };

  it 'sends cyclic attributes and parameters' => sub {
    my %node = (name => 'a');
    $node{children} = [\%node];
    # The SDK would catch a die
    local $SIG{ALRM}
      = sub { print STDERR "endless recursion\n"; POSIX::_exit(1) };
    alarm 5;
    my $sent = eval {
      Sentry::SDK->logger->info('Tree %s', [\%node], { tree => \%node });
      my ($log) = sent_logs->@*;
      [map { $log->{attributes}{$_} } 'sentry.message.parameter.0', 'tree'];
    };
    alarm 0;
    my $tree = '{"children":["[Circular ~]"],"name":"a"}';

    is_deeply [$@, $sent],
      ['', [map { { type => 'string', value => $tree } } 1 .. 2]];
  };

  it 'sends cyclic attributes of the scope' => sub {
    my %node = (name => 'a');
    $node{self}     = \%node;
    $node{children} = [\%node];
    # Copying the cycle would recurse until memory runs out: stopped at
    # perl's warning about deep recursion, or after 5 seconds
    local $SIG{__WARN__} = sub ($warning) { die $warning };
    local $SIG{ALRM}
      = sub { print STDERR "endless recursion\n"; POSIX::_exit(1) };
    alarm 5;
    my $sent = eval {
      Sentry::Scope->get_isolation_scope->set_attributes({ tree => \%node });
      Sentry::SDK->logger->info('Tree');
      sent_logs->[0]{attributes}{tree};
    };
    alarm 0;

    is_deeply [$@, $sent],
      [
        '',
        {
          type  => 'string',
          value =>
          '{"children":["[Circular ~]"],"name":"a","self":"[Circular ~]"}'
        }
      ];
  };

  it 'passes logs to before_send_log, which may change or drop them' => sub {
    my $stderr = stderr_of {
      init(
        before_send_log => sub ($log, $hint) {
          die "broken\n" if $log->{body} eq 'fail';
          return undef   if $log->{body} eq 'drop';
          $log->{attributes}{seen} = 1;
          return $log;
        }
      );
      Sentry::SDK->logger->info($_) for qw(keep drop fail);
    };
    my $logs = sent_logs;

    is_deeply [
      [map { [$_->{body}, $_->{attributes}{seen}] } $logs->@*],
      [map { $_->{category} } $transport->discarded_events->@*],
      [map { $_->{reason} } $transport->discarded_events->@*],
      $stderr,
      ],
      [
        [[keep => { type => 'integer', value => 1 }]],
        [qw(log_byte log_item log_byte log_item)],
        [qw(before_send before_send callback_error callback_error)],
        "[Sentry] ERROR: before_send_log failed, dropping it: broken\n",
      ];
  };

  it 'sends batches of 100 logs right away, the rest when flushed' => sub {
    Sentry::SDK->logger->info("log $_") for 1 .. 101;
    my @before_flush = map { scalar $_->@* } sent_batches->@*;
    Sentry::SDK->flush;

    is_deeply [\@before_flush, [map { scalar $_->@* } sent_batches->@*]],
      [[100], [100, 1]];
  };

  it 'sends envelopes without trace header: a batch may span traces' => sub {
    Sentry::SDK->logger->info('one');
    Sentry::SDK->flush;
    my ($envelope) = $transport->envelopes->@*;

    is_deeply [
      [sort keys $envelope->headers->%*],
      [map { $_->headers } $envelope->items->@*]
      ],
      [
        ['sdk'],
        [{
          content_type => 'application/vnd.sentry.items.log+json',
          item_count   => 1
        }]
      ];
  };

  it 'sends what was collected when the client closes, nothing after' => sub {
    Sentry::SDK->logger->info('before');
    Sentry::SDK->close;
    Sentry::SDK->logger->info('after');

    is_deeply [map { $_->{body} } map { $_->@* } sent_batches->@*],
      ['before'];
  };

  it 'sends a batch with the next log once the first waited long enough' =>
    sub {
      Sentry::SDK->logger->info('first');
      $clock->advance(4.9);
      Sentry::SDK->logger->info('in time');
      my $before = sent_batches;
      $clock->advance(0.1);
      Sentry::SDK->logger->info('the next');

      is_deeply [$before, [map { [map { $_->{body} } @$_] } sent_batches->@*]],
      [[], [['first', 'in time', 'the next']]];
    };

  it 'drops what a before_send_log logs itself, instead of recursing' => sub {
    init(
      before_send_log => sub ($log, $) {
        Sentry::SDK->logger->info("about $log->{body}");
        return $log;
      }
    );
    Sentry::SDK->logger->info('outer');

    is_deeply [[map { $_->{body} } sent_logs->@*], discards(),],
      [['outer'], [[ignored => 'log_byte', !!1], [ignored => 'log_item', 1]]];
  };

  it 'sends metrics a before_send_log records' => sub {
    init(
      before_send_log => sub ($log, $) {
        Sentry::SDK->metrics->count('logs.seen');
        return $log;
      },
      before_send_metric => sub ($metric, $) {
        Sentry::SDK->metrics->count('recursion');
        return $metric;
      },
    );
    Sentry::SDK->logger->info('outer');
    Sentry::SDK->flush;

    is_deeply [
      [map { $_->{body} } sent_logs->@*],
      [map { $_->{name} } $transport->metrics->@*]
      ],
      [['outer'], ['logs.seen']];
  };

  # Spec: telemetry/logs/#debug-mode
  it 'prints what it sends with debug' => sub {
    my $stderr = stderr_of {
      init(debug => 1);
      Sentry::SDK->logger->warn('disk %s full', ['/var']);
      Sentry::Internal::Logger::logger()->set_debug(0);
    };

    is_deeply [grep {/Sentry::Logs/} split /\n/, $stderr],
      ['[Sentry::Logs] [warn] disk /var full'];
  };

  it 'reports wrong arguments instead of dying' => sub {
    my $stderr = stderr_of {
      Sentry::SDK->logger->info;
      Sentry::SDK->logger->info('took %d ms', ['abc'], 'extra');
      Sentry::SDK->logger->info('took %99999999999999999999d ms', [3]);
    };

    is_deeply [[map { $_->{body} } sent_logs->@*], [split /\n/, $stderr]],
      [
        ['took 0 ms', 'took %99999999999999999999d ms'],
        [
          '[Sentry] WARNING: Dropping a log without body',
          q{[Sentry] WARNING: Sentry::Logs: ignoring argument 'extra'},
        ]
      ];
  };

  # Spec: telemetry/client-reports/#log-byte-outcomes
  it 'counts logs it drops as invalid, with their bytes' => sub {
    stderr_of {
      Sentry::SDK->logger->info;
      Sentry::Scope->get_current_scope->capture_log(
        { level => 'loud', body => 'hello' });
    };

    is_deeply [sent_logs(), discards(),],
      [[], [[invalid => 'log_byte', !!1], [invalid => 'log_item', 2]]];
  };
};

describe 'Sentry::Client->send_due' => sub {
  before each => sub {
    fresh_scopes();
    init();
  };

  my $sent_types = sub () {
    return [map { [map { $_->type } $_->items->@*] }
        splice $transport->envelopes->@*];
  };

  it 'sends the buffers that are due and tells whether it sent any' => sub {
    my $client = Sentry::SDK->get_client;
    my $clock  = Sentry::Test::Clock->freeze;
    Sentry::SDK->logger->info('log');
    Sentry::SDK->metrics->count('metric');
    my @before = (
      Sentry::Internal::Client::Cores->of($client)->send_due,
      $sent_types->()
    );
    $clock->advance(5);

    is_deeply [
      @before,
      Sentry::Internal::Client::Cores->of($client)->send_due,
      $sent_types->(),
      Sentry::Internal::Client::Cores->of($client)->send_due,
      $sent_types->(),
      ],
      [!!0, [], !!1, [['log'], ['trace_metric']], !!0, []];
  };

  it 'lets logs and metrics wait batch_flush_interval seconds' => sub {
    my $clock = Sentry::Test::Clock->freeze;
    init(batch_flush_interval => 0.5);
    Sentry::SDK->logger->info('log');
    Sentry::SDK->metrics->count('metric');
    my @early = ($clock->advance(0.4)->run_due, $sent_types->());

    is_deeply [@early, $clock->advance(0.1)->run_due, $sent_types->()],
      [!!0, [], !!1, [['log'], ['trace_metric']]];
  };
};

describe 'Sentry::Envelope::Item' => sub {
  it 'counts the logs of a batch the sender process parsed' => sub {
    my $envelope = Sentry::Envelope->new->add_item(
      Sentry::Envelope::Item->for_batch(
        Sentry::Internal::ItemType::LOG,
        [{ body => 'a' }, {}]
      )
    );
    my ($parsed) = Sentry::Envelope->parse($envelope->serialize)->items->@*;

    is_deeply [$parsed->category, [$parsed->quantities]],
      [
        log_item => [
          [Sentry::Internal::DataCategory::LOG_ITEM, 2],
          [Sentry::Internal::DataCategory::LOG_BYTE, length $parsed->payload]
        ]
      ];
  };

  it 'counts the logs of a batch and their bytes in client reports' => sub {
    my $item
      = Sentry::Envelope::Item->for_batch(Sentry::Internal::ItemType::LOG,
        [{ body => 'a' }, {}]);

    is_deeply [$item->quantities],
      [
        [Sentry::Internal::DataCategory::LOG_ITEM, 2],
        [
          Sentry::Internal::DataCategory::LOG_BYTE,
          length encode_json($item->payload)
        ]
      ];
  };
};

runtests;
