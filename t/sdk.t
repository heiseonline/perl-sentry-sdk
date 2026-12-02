use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Mock::Sentry::Client;
use Mock::Sentry::Transport::HTTP;
use Mojo::Exception;
use Mojo::Util 'dumper';
use Capture::Tiny 'capture_stderr';
use Sentry::Hub;
use Sentry::Logger 'logger';
use Sentry::SDK;
use Sentry::Severity;
use Sentry::Tracing::Span;
use Sys::Hostname 'hostname';
use Test::Exception;
use Test::Spec;
use version;

sub default_options () {
  return (
    _metadata => {
      sdk => {
        name     => 'sentry.perl',
        packages =>
          [{ name => 'cpan:Sentry-SDK', version => "$Sentry::SDK::VERSION" }],
        version => $Sentry::SDK::VERSION
      }
    },
    default_integrations   => 1,
    attach_stacktrace      => 1,
    ignore_errors          => [],
    ignore_transactions    => [],
    include_source_context => 1,
    max_breadcrumbs        => 100,
    max_spans              => 1000,
    max_value_length       => 8192,
    normalize_depth        => 10,
    normalize_max_breadth  => 1000,
    sample_rate            => 1,
    server_name            => hostname(),
  );
}

describe 'Sentry::SDK' => sub {
  my $hub;

  before each => sub {
    $hub = Sentry::Hub->get_current_hub();
    $hub->reset();
  };

  it 'has a $VERSION' => sub {
    isa_ok $Sentry::SDK::VERSION => 'version';
  };

  describe 'init()' => sub {
    before each => sub {
      $Sentry::SDK::VERSION = version->declare('v1.1.1');

      Sentry::SDK->init({
        release            => 'my release',
        dsn                => 'https://key@example.com/1',
        traces_sample_rate => 0.5,
        environment        => 'my env',
        debug              => 1,
      });
    };

    it 'creates a client' => sub {
      isa_ok $hub->client, 'Sentry::Client';
    };

    it 'passes normalized options to the client' => sub {
      is_deeply $hub->client->get_options,
        {
          default_options(),
          debug              => 1,
          dsn                => 'https://key@example.com/1',
          environment        => 'my env',
          release            => 'my release',
          traces_sample_rate => 0.5,
        };
    };

    it 'does not modify the given options' => sub {
      my %options = (
        dsn                       => 'https://key@example.com/1',
        trace_propagation_targets => 'example',
        _metadata                 => { custom => 1 },
      );
      Sentry::SDK->init(\%options);

      is_deeply [
        \%options,
        $hub->client->get_options->@{qw(trace_propagation_targets _metadata)}
        ],
        [
          {
            dsn                       => 'https://key@example.com/1',
            trace_propagation_targets => 'example',
            _metadata                 => { custom => 1 }
          },
          ['example'],
          { custom => 1, +{ default_options() }->{_metadata}->%* },
        ];
    };

    it 'sets the logger context' => sub {
      is_deeply(logger->active_contexts, ['*']);
    };

    it 'reads options from ENV' => sub {
      local $ENV{SENTRY_DSN}                = 'https://env@example.com/1';
      local $ENV{SENTRY_RELEASE}            = 'release from env';
      local $ENV{SENTRY_TRACES_SAMPLE_RATE} = '0.123';
      local $ENV{SENTRY_ENVIRONMENT}        = 'environment from env';
      local $ENV{SENTRY_MAX_BREADCRUMBS}    = '5';

      Sentry::SDK->init();

      is_deeply $hub->client->get_options,
        {
          default_options(),
          dsn                => 'https://env@example.com/1',
          environment        => 'environment from env',
          max_breadcrumbs    => 5,
          release            => 'release from env',
          traces_sample_rate => 0.123,
        };
    };

    it 'ignores empty environment variables' => sub {
      local $ENV{SENTRY_TRACES_SAMPLE_RATE} = '';
      local $ENV{SENTRY_MAX_BREADCRUMBS}    = '';

      my $stderr = capture_stderr {
        Sentry::SDK->init({ dsn => 'https://key@example.com/1' })
      };

      is_deeply [$stderr, $hub->client->get_options],
        ['', { default_options(), dsn => 'https://key@example.com/1' }];
    };

    it 'disables SDK if DSN is empty' => sub {
      Sentry::SDK->init({ dsn => '' });

      is($hub->client, undef, 'client is undefined');

      lives_ok { Sentry::SDK->capture_message('foo') };
    };
  };

  describe 'message sending' => sub {
    my $client;

    before each => sub {
      $client = Mock::Sentry::Client->new;
      $hub->client($client);
    };

    it 'capture_message()' => sub {
      my $event_id
        = Sentry::SDK->capture_message('foo', Sentry::Severity->Warning);

      my $captured = $client->_captured_message;
      isa_ok $captured->{scope}, 'Sentry::Hub::Scope';
      is_deeply [
        $event_id, Sentry::SDK->last_event_id,
        $captured->@{qw(message level hint)}
        ],
        [
          'mock-event-id', 'mock-event-id',
          'foo',           'warning',
          { capture_context => undef }
        ];
    };

    it 'capture_event()' => sub {
      my $event    = { foo   => 'bar' };
      my $context  = { level => Sentry::Severity->Error };
      my $event_id = Sentry::SDK->capture_event($event, $context);

      my $captured = $client->_captured_message;
      isa_ok $captured->{scope}, 'Sentry::Hub::Scope';
      is_deeply [$event_id, $captured->@{qw(event hint)}],
        ['mock-event-id', $event, { capture_context => $context }];
    };

    it 'capture_exception()' => sub {
      my $exception = Mojo::Exception->new('ohoh');
      my $context   = { level => Sentry::Severity->Warning };
      my $event_id  = Sentry::SDK->capture_exception($exception, $context);

      my $captured = $client->_captured_message;
      isa_ok $captured->{scope}, 'Sentry::Hub::Scope';
      is_deeply [$event_id, $captured->@{qw(exception hint)}],
        ['mock-event-id', $exception, { capture_context => $context }];
    };

    it 'returns undef and keeps last_event_id for dropped events' => sub {
      Sentry::SDK->capture_message('sent');
      $client->event_id(undef);

      is_deeply [Sentry::SDK->capture_message('dropped'),
        Sentry::SDK->last_event_id],
        [undef, 'mock-event-id'];
    };
  };

  describe 'flush() and close()' => sub {
    it 'delegate to the client' => sub {
      my $transport = Mock::Sentry::Transport::HTTP->new;
      $hub->client(Sentry::Client->new(_transport => $transport));

      my @results = (Sentry::SDK->flush(1), Sentry::SDK->close(2));
      Sentry::SDK->capture_message('too late');

      is_deeply [\@results, $transport->flushes, $transport->events_sent],
        [[1, 1], [1, 2], []];
    };

    it 'succeed without a client' => sub {
      is_deeply [Sentry::SDK->flush, Sentry::SDK->close], [1, 1];
    };
  };

  it 'configure_scope()' => sub {
    my %user = (id => 1, email => 'john.doe@example.com');

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tag(foo => 'bar');
      $scope->set_user({%user});
    });

    my $scope = $hub->get_current_scope();
    is_deeply $scope->tags => { foo => 'bar' };
    is_deeply $scope->user => \%user;
  };

  it 'sets scope data' => sub {
    Sentry::SDK->set_tag(a => 1);
    Sentry::SDK->set_tags({ b => 2 });
    Sentry::SDK->set_extra(c => 3);
    Sentry::SDK->set_extras({ d => 4 });
    Sentry::SDK->set_context(e => { f => 5 });
    Sentry::SDK->set_user({ id => 6 });
    Sentry::SDK->set_level(Sentry::Severity->Warning);

    my $scope = $hub->get_current_scope;
    is_deeply [
      $scope->tags, $scope->extra, $scope->contexts,
      $scope->user, $scope->level
      ],
      [
        { a  => 1, b => 2 },
        { c  => 3, d => 4 },
        { e  => { f => 5 } },
        { id => 6 },
        'warning'
      ];
  };

  it 'with_scope() isolates changes and returns the result' => sub {
    my $result = Sentry::SDK->with_scope(sub ($scope) {
      Sentry::SDK->set_tag(inner => 1);
      return $hub->get_current_scope == $scope ? 'current' : 'other';
    });

    is_deeply [$result, $hub->get_current_scope->tags], ['current', {}];
  };

  it 'get_current_span()' => sub {
    my $span = Sentry::Tracing::Span->new;
    $hub->get_current_scope->set_span($span);

    is(Sentry::SDK->get_current_span, $span);
  };

  it 'add_breadcrumb()' => sub {
    my %breadcrumb = (
      type      => 'query',
      category  => 'mycat',
      data      => { my => 'data' },
      timestamp => time,
    );

    Sentry::SDK->add_breadcrumb({%breadcrumb});

    is_deeply $hub->get_current_scope()->breadcrumbs, [{%breadcrumb}];
  };

  it 'start_transaction()' => sub {
    Sentry::SDK->init({
      dsn => 'https://key@example.com/1', traces_sample_rate => 1, });

    my $tx
      = Sentry::SDK->start_transaction(
        { name     => 'my transaction name', op => 'my.op', },
        { 'mydata' => { foo => 'bar' } });

    isa_ok $tx, 'Sentry::Tracing::Transaction';
    is $tx->name => 'my transaction name';
    is $tx->op   => 'my.op';
    ok defined $tx->start_timestamp;
    is_deeply [$tx->tags, $tx->sample_rate, $tx->sampling_method,
      $tx->sampled],
      [{}, 1, 'client_rate', 1];
  };
};

runtests;
