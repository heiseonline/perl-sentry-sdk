use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Mock::Sentry::Client;
use Mock::Sentry::Transport::HTTP;
use Exception::Class ('My::SDK::Exception');
use Fixture::SDK   ();
use Local::Capture qw(stderr_of);
use Cwd            ();
use Local::Options qw(unset_options);
use Local::Scopes  qw(fresh_scopes);
use Sentry::Internal::Logger 'logger';
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;
use Sentry::Severity;
use Sentry::Tracing::Span;
use Sys::Hostname 'hostname';
use version;

# Where Fixture::SDK calls init
my $INIT_AT = "$INC{'Fixture/SDK.pm'} line 10";

sub default_options () {
  return (
    unset_options(),
    _metadata => {
      sdk => {
        name     => 'sentry.perl',
        packages => [{
          name    => 'cpan:Sentry-SDK',
          version => "$Sentry::SDK::Version::VERSION"
        }],
        version => "$Sentry::SDK::Version::VERSION"
      }
    },
    default_integrations        => !!1,
    attach_stacktrace           => !!0,
    auto_session_tracking       => !!1,
    batch_flush_interval        => 5,
    capture_failed_requests     => !!1,
    context_tags                => [],
    enable_logs                 => [],
    failed_request_status_codes => [[500, 599]],
    environment                 => 'production',
    http_timeout                => 2,
    ignore_errors               => [],
    ignore_spans                => [],
    group_by_context_line       => !!1,
    include_local_variables     => !!1,
    include_source_context      => !!1,
    max_attachment_size         => 20 * 1024 * 1024,
    max_breadcrumbs             => 100,
    max_value_length            => 8192,
    propagate_traceparent       => !!0,
    normalize_depth             => 10,
    normalize_max_breadth       => 1000,
    project_root                => Cwd::getcwd(),
    sample_rate                 => 1,
    send_client_reports         => !!1,
    shutdown_timeout            => 2,
    server_name                 => hostname(),
    trace_health_checks         => !!0,
    trace_ignore_status_codes   => [],
    trace_options_requests      => !!0,
    transport_compression_level => 6,
    transport_queue_size        => 100,
    trust_incoming_sampling     => !!1,

    db_query_source_threshold_ms     => 100,
    enable_backpressure_handling     => !!1,
    enable_db_query_source           => !!1,
    enable_http_request_source       => !!1,
    http_request_source_threshold_ms => 100,
    template_span_min_duration_ms    => 1,

    # Set by Local::Hermetic
    send_in_tests => 1,
  );
}

sub scope_data ($scope) {
  return { map { ($_ => scalar $scope->$_) }
      qw(breadcrumbs contexts extra level tags user) };
}

sub client () { Sentry::SDK->get_client }

sub bind_client ($client) {
  Sentry::Scope->get_global_scope->set_client($client);
}

describe 'Sentry::SDK' => sub {
  before each => sub {
    fresh_scopes();
  };

  it 'has a $VERSION' => sub {
    isa_ok $Sentry::SDK::VERSION => 'version';
  };

  describe 'init()' => sub {
    around sub ($example) {
      local $Sentry::SDK::Version::VERSION = 'v1.1.1';
      $example->();
    };

    before each => sub {
      # Its session would be sent by the next init, to example.com
      Sentry::SDK->init({
        release               => 'my release',
        dsn                   => 'https://key@example.com/1',
        traces_sample_rate    => 0.5,
        environment           => 'my env',
        debug                 => 1,
        auto_session_tracking => 0,
      });
    };

    # The examples' inits, debug => 0 aside, leave it to SENTRY_DEBUG
    after each => sub {
      logger->active_contexts([]);
    };

    it 'creates a client' => sub {
      isa_ok client, 'Sentry::Client';
    };

    it 'passes normalized options to the client' => sub {
      is_deeply client->get_options,
        {
          default_options(),
          auto_session_tracking => !!0,
          debug                 => !!1,
          dsn                   => 'https://key@example.com/1',
          environment           => 'my env',
          release               => 'my release',
          traces_sample_rate    => 0.5,
        };
    };

    it 'does not modify the given options' => sub {
      my %options = (
        dsn                       => 'https://key@example.com/1',
        trace_propagation_targets => 'example',
        _metadata                 => { custom => 1 },
      );
      Sentry::SDK->init(\%options);
      my %default = default_options();

      is_deeply [
        \%options,
        client->get_options->@{qw(trace_propagation_targets _metadata)}
        ],
        [
          {
            dsn                       => 'https://key@example.com/1',
            trace_propagation_targets => 'example',
            _metadata                 => { custom => 1 }
          },
          ['example'],
          { custom => 1, $default{_metadata}->%* },
        ];
    };

    it 'sets the logger context' => sub {
      is_deeply(logger->active_contexts, ['*']);
    };

    # Each init configures the debug output anew: an earlier init's debug
    # must not outlive it
    it 'leaves debug output to SENTRY_DEBUG unless debug is given' => sub {
      my @contexts;
      stderr_of {    # debug output of the inits without DSN
        @contexts = map {
          my ($variable, $options) = $_->@*;
          local $ENV{SENTRY_DEBUG} = $variable;
          Sentry::SDK->init({ debug => 1 });
          Sentry::SDK->init($options);
          logger->active_contexts;
          } ['', {}], ['Tracing', {}], ['1', { debug => 0 }],
          ['', { debug => 1 }];
      };

      is_deeply \@contexts, [[], ['Tracing'], [], ['*']];
    };

    it 'reads options from ENV' => sub {
      local $ENV{SENTRY_DSN}                = 'https://env@example.com/1';
      local $ENV{SENTRY_RELEASE}            = 'release from env';
      local $ENV{SENTRY_TRACES_SAMPLE_RATE} = '0.123';
      local $ENV{SENTRY_ENVIRONMENT}        = 'environment from env';
      local $ENV{SENTRY_MAX_BREADCRUMBS}    = '5';
      local $ENV{SENTRY_SEND_DEFAULT_PII}   = 'true';
      local $ENV{SENTRY_SAMPLE_RATE}        = '0.25';
      local $ENV{SENTRY_SERVER_NAME}        = 'web7';
      local $ENV{SENTRY_DIST}               = '42';
      local $ENV{SENTRY_ENABLE_LOGS}        = 'MojoLog,Log4perl';

      Sentry::SDK->init();

      is_deeply client->get_options,
        {
          default_options(),
          dist               => '42',
          dsn                => 'https://env@example.com/1',
          enable_logs        => [qw(Log4perl MojoLog)],
          environment        => 'environment from env',
          max_breadcrumbs    => 5,
          release            => 'release from env',
          sample_rate        => 0.25,
          send_default_pii   => !!1,
          server_name        => 'web7',
          traces_sample_rate => 0.123,
        };
    };

    # A misconfigured SDK must not run on as if configured
    it 'dies on invalid options and environment variables, at the caller' =>
      sub {
        my %never  = (max_request_body_size => 'never');
        my $option = dies { Fixture::SDK::init(\%never) };
        my $valid  = dies { Sentry::SDK->init({}) };
        local $ENV{SENTRY_SAMPLE_RATE} = 'often';
        my $variable = dies { Fixture::SDK::init({}) };

        is_deeply [$option, $valid, $variable],
        [
            q{Invalid option max_request_body_size, 'never': }
          . "not one of none, small, medium, always at $INIT_AT.\n",
          undef,
          q{Invalid SENTRY_SAMPLE_RATE 'often': }
          . "not a number between 0 and 1 at $INIT_AT.\n",
        ];
      };

    it 'ignores empty environment variables' => sub {
      local $ENV{SENTRY_TRACES_SAMPLE_RATE} = '';
      local $ENV{SENTRY_MAX_BREADCRUMBS}    = '';
      local $ENV{SENTRY_SEND_DEFAULT_PII}   = '';

      my $stderr = stderr_of {
        Sentry::SDK->init({ dsn => 'https://key@example.com/1' })
      };

      is_deeply [$stderr, client->get_options],
        ['', { default_options(), dsn => 'https://key@example.com/1' }];
    };

    # Without a DSN outside of requests is common, e.g. in development
    it 'warns once in a CGI request that it has no DSN' => sub {
      logger->active_contexts([]);    # enabled by tests before
      my $outside   = stderr_of { Sentry::SDK->init({}) };
      my $debugging = stderr_of { Sentry::SDK->init({ debug => 1 }) };
      logger->active_contexts([]);
      local $ENV{GATEWAY_INTERFACE} = 'CGI/1.1';
      my $in_request = stderr_of { Sentry::SDK->init({}) for 1 .. 2 };
      my $turned_off = stderr_of { Sentry::SDK->init({ dsn => '' }) };

      is_deeply [
        $outside,
        [$debugging  =~ /^\[Sentry\] (Sentry::SDK sends nothing)/mg],
        [$in_request =~ /^\[Sentry\] WARNING: (Sentry::SDK sends nothing)/mg],
        $turned_off,
        ],
        ['', ['Sentry::SDK sends nothing'], ['Sentry::SDK sends nothing'], ''];
    };

    # A typo found while debugging is cheap; in production a warning must do
    it 'dies on unknown options with debug, at the call of init' => sub {
      my %typo   = (debug => 1, traces_sample_rat => 1);
      my $stderr = stderr_of {
        eval { Fixture::SDK::init(\%typo) }
      };
      my $error = $@;
      logger->active_contexts([]);

      is_deeply [$error, $stderr],
        ["Unknown option traces_sample_rat at $INIT_AT.\n", ''];
    };

    # https://develop.sentry.dev/sdk/foundations/client/#spec-client-resolution
    it 'disables SDK if DSN is empty' => sub {
      Sentry::SDK->init({ dsn => '' });

      is_deeply [ref client, ref Sentry::SDK->get_global_scope->client],
        [('Sentry::Client::NoOp') x 2];

      ok eval { Sentry::SDK->capture_message('foo'); 1 };
    };

    it 'stays off, warning once, if its transport cannot be created' => sub {
      logger->active_contexts([]);    # enabled by tests before
      Sentry::SDK->init({ dsn => 'https://key@example.com/1' });
      my $stderr = stderr_of {
        Sentry::SDK->init({
          dsn       => 'https://key@example.com/1',
          transport => 'Broken::Transport'
        })
          for 1 .. 2;
      };

      is_deeply [
        ref client,
        [$stderr =~ /^\[Sentry\] WARNING: (.*?) at \S+ line \d+\.$/mg]
        ],
        [
          'Sentry::Client::NoOp',
          [
              'Sentry::SDK sends nothing: its transport could not be created: '
            . 'no queue configured'
          ]
        ];
    };

    describe 'under a test harness' => sub {
      my $remote = 'https://key@sentry.example.com/1';

      # Whether init made a client that sends, under the harness and with
      # the variable that opts in unset (the tests set it, see
      # Local::Hermetic)
      my $sends = sub (%options) {
        local $ENV{HARNESS_ACTIVE}       = 1;
        local $ENV{SENTRY_SEND_IN_TESTS} = '';
        Sentry::SDK->init(\%options);
        return client->is_active;
      };

      it 'sends nothing to a Sentry elsewhere' => sub {
        my $log
          = stderr_of { $sends->(dsn => $remote, debug => 1) for 1 .. 2 };
        logger->active_contexts([]);

        is_deeply [
          $sends->(dsn => $remote),
          ref client,
          defined Sentry::SDK->capture_message('lost'),
          [$log =~ /^\[Sentry\] (Sentry::SDK sends nothing: tests .*)$/mg]
          ],
          [
            !!0,
            'Sentry::Client::NoOp',
            !!0,
            [
                'Sentry::SDK sends nothing: tests run (HARNESS_ACTIVE) and the'
              . ' DSN is not on this host; send_in_tests sends all the same'
            ]
          ];
      };

      it 'sends to its own transport, a Sentry on this host, or if asked' =>
        sub {
          my @sends = (
            $sends->(
              dsn       => $remote,
              transport => Mock::Sentry::Transport::HTTP->new
            ),
            $sends->(dsn => 'http://key@127.0.0.1:9/1'),
            $sends->(dsn => 'http://key@localhost:9/1'),
            $sends->(dsn => $remote, send_in_tests => 1),
            do {
              local $ENV{SENTRY_SEND_IN_TESTS} = 1;
              local $ENV{HARNESS_ACTIVE}       = 1;
              Sentry::SDK->init({ dsn => $remote });
              client->is_active;
            },
            do {
              delete local $ENV{HARNESS_ACTIVE};
              Sentry::SDK->init({ dsn => $remote });
              client->is_active;
            },
          );

          is_deeply \@sends, [(!!1) x 6];
        };

      it 'captures with Sentry::Test whatever the DSN' => sub {
        local $ENV{HARNESS_ACTIVE}       = 1;
        local $ENV{SENTRY_SEND_IN_TESTS} = '';
        my $sentry = Sentry::Test->start;
        Sentry::SDK->init({ dsn => $remote });
        Sentry::SDK->capture_message('kept');
        my @messages = map { $_->{message} } $sentry->events->@*;
        Sentry::Test->stop;

        is_deeply \@messages, ['kept'];
      };
    };

    it 'closes the previous client' => sub {
      my $transport = Mock::Sentry::Transport::HTTP->new;
      my $previous  = Sentry::Client->new(transport => $transport);
      bind_client($previous);

      Sentry::SDK->init({ dsn => 'https://key@example.com/1' });

      is_deeply [$transport->flushes, $previous->is_active,
        client != $previous],
        [[2], !!0, !!1];
    };
  };

  # The names the web integrations give, for applications routing themselves
  describe 'http_transaction_name()' => sub {
    it 'puts the method in front, known methods only' => sub {
      is_deeply [
        map { Sentry::SDK->http_transaction_name($_->@*) }
          ['GET', '/articles/:id'],
        ['post', 'My::App#show'],
        ['FOO',  '/articles/:id'],
        [undef,  '/articles/:id'],
        ['',     '/articles/:id'],
        ],
        [
          'GET /articles/:id',
          'POST My::App#show',
          '_OTHER /articles/:id',
          'GET /articles/:id',
          'GET /articles/:id',
        ];
    };
  };

  describe 'message sending' => sub {
    my $client;

    before each => sub {
      $client = Mock::Sentry::Client->new;
      bind_client($client);
    };

    it 'capture_message()' => sub {
      my $event_id
        = Sentry::SDK->capture_message('foo', Sentry::Severity::WARNING);

      my $captured = $client->last_captured;
      isa_ok $captured->{scope}, 'Sentry::Scope';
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
      my $context  = { level => Sentry::Severity::ERROR };
      my $event_id = Sentry::SDK->capture_event($event, $context);

      my $captured = $client->last_captured;
      isa_ok $captured->{scope}, 'Sentry::Scope';
      is_deeply [$event_id, $captured->@{qw(event hint)}],
        ['mock-event-id', $event, { capture_context => $context }];
    };

    it 'capture_exception()' => sub {
      my $exception = My::SDK::Exception->new('ohoh');
      my $context   = { level => Sentry::Severity::WARNING };
      my $event_id  = Sentry::SDK->capture_exception($exception, $context);

      my $captured = $client->last_captured;
      isa_ok $captured->{scope}, 'Sentry::Scope';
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
      bind_client(Sentry::Client->new(transport => $transport));

      my @results = (Sentry::SDK->flush(1), Sentry::SDK->close(2));
      Sentry::SDK->capture_message('too late');

      is_deeply [\@results, $transport->flushes, $transport->events_sent],
        [[1, 1], [1, 2], []];
    };

    it 'succeed without a client' => sub {
      is_deeply [Sentry::SDK->flush, Sentry::SDK->close], [1, 1];
    };
  };

  it 'configure_scope() passes the isolation scope' => sub {
    bind_client(Mock::Sentry::Client->new);
    my %user = (id => 1, email => 'john.doe@example.com');

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tag(foo => 'bar');
      $scope->set_user({%user});
    });

    my $scope = Sentry::SDK->get_isolation_scope;
    is_deeply [$scope->tags, $scope->user,
      Sentry::SDK->get_current_scope->tags],
      [{ foo => 'bar' }, \%user, {}];
  };

  it 'sets scope data on the isolation scope' => sub {
    bind_client(Mock::Sentry::Client->new);
    Sentry::SDK->set_tag(a => 1);
    Sentry::SDK->set_tags({ b => 2 });
    Sentry::SDK->set_extra(c => 3);
    Sentry::SDK->set_extras({ d => 4 });
    Sentry::SDK->set_context(e => { f => 5 });
    Sentry::SDK->set_user({ id => 6 });
    Sentry::SDK->set_level(Sentry::Severity::WARNING);
    Sentry::SDK->add_breadcrumb({ message => 'crumb', timestamp => 7 });

    is_deeply [
      map { scope_data($_) } Sentry::SDK->get_isolation_scope,
      Sentry::SDK->get_current_scope
      ],
      [
        {
          breadcrumbs => [{ message => 'crumb', timestamp => 7 }],
          contexts    => { e => { f => 5 } },
          extra       => { c => 3, d => 4 },
          level       => 'warning',
          tags        => { a  => 1, b => 2 },
          user        => { id => 6 },
        },
        scope_data(Sentry::Scope->new),
      ];
  };

  describe 'with_scope()' => sub {
    it 'clones the current scope and returns the result' => sub {
      my $outer = Sentry::SDK->get_current_scope;
      $outer->set_tag(outer => 1);

      my @result = Sentry::SDK->with_scope(sub ($scope) {
        $scope->set_tag(inner => 1);
        return (
          Sentry::SDK->get_current_scope == $scope ? 'current' : 'other',
          $scope->tags);
      });

      is_deeply [@result, Sentry::SDK->get_current_scope == $outer,
        $outer->tags],
        ['current', { outer => 1, inner => 1 }, 1, { outer => 1 }];
    };

    it 'keeps the isolation scope' => sub {
      my $isolation = Sentry::SDK->get_isolation_scope;
      my $inside
        = Sentry::SDK->with_scope(sub ($) { Sentry::SDK->get_isolation_scope });

      ok $inside == $isolation;
    };

    it 'restores the scope and rethrows exceptions' => sub {
      my $outer = Sentry::SDK->get_current_scope;
      my $error = My::SDK::Exception->new('inner');

      eval {
        Sentry::SDK->with_scope(sub ($) { die $error });
      };

      is_deeply [$@, Sentry::SDK->get_current_scope == $outer], [$error, 1];
    };
  };

  describe 'with_isolation_scope()' => sub {
    it 'clones the isolation and the current scope' => sub {
      my @outer
        = (Sentry::SDK->get_isolation_scope, Sentry::SDK->get_current_scope);
      $outer[0]->set_tag(isolation => 1);
      $outer[1]->set_tag(current   => 1);

      my @inside = Sentry::SDK->with_isolation_scope(sub ($scope) {
        Sentry::SDK->set_tag(inner => 1);
        return (
          $scope == Sentry::SDK->get_isolation_scope,
          map { $_->tags } Sentry::SDK->get_isolation_scope,
          Sentry::SDK->get_current_scope
        );
      });

      is_deeply [
        @inside,
        Sentry::SDK->get_isolation_scope == $outer[0],
        Sentry::SDK->get_current_scope == $outer[1],
        map { $_->tags } @outer
        ],
        [
          1,
          { isolation => 1, inner => 1 },
          { current   => 1 },
          1, 1,
          { isolation => 1 },
          { current   => 1 }
        ];
    };

    it 'restores the scopes and rethrows exceptions' => sub {
      my @outer
        = (Sentry::SDK->get_isolation_scope, Sentry::SDK->get_current_scope);

      eval {
        Sentry::SDK->with_isolation_scope(sub ($) { die "inner\n" });
      };

      is_deeply [
        $@,
        Sentry::SDK->get_isolation_scope == $outer[0],
        Sentry::SDK->get_current_scope == $outer[1]
        ],
        ["inner\n", 1, 1];
    };

    it 'keeps last_event_id per isolation scope' => sub {
      bind_client(Mock::Sentry::Client->new(event_id => 'outer'));
      Sentry::SDK->capture_message('outer');

      my $inner = Sentry::SDK->with_isolation_scope(sub ($) {
        client->event_id('inner');
        Sentry::SDK->capture_message('inner');
        return Sentry::SDK->last_event_id;
      });

      is_deeply [$inner, Sentry::SDK->last_event_id], ['inner', 'outer'];
    };
  };

  describe 'get_client()' => sub {
    # Spec: foundations/state-management/scopes/#spec-global-scope
    it 'is the NoOp client of the global scope before init' => sub {
      my $global = Sentry::SDK->get_global_scope->client;

      is_deeply [ref $global, Sentry::SDK->get_client == $global],
        ['Sentry::Client::NoOp', !!1];
    };

    it 'is a client that captures nothing before init' => sub {
      my $client = Sentry::SDK->get_client;

      is_deeply [
        ref $client,                          $client->is_active,
        Sentry::SDK->capture_message('lost'), Sentry::SDK->last_event_id,
        Sentry::SDK->flush
        ],
        ['Sentry::Client::NoOp', !!0, undef, undef, 1];
    };
  };

  # https://develop.sentry.dev/sdk/foundations/client/: a disabled SDK
  # records no breadcrumbs and calls no configure_scope callback
  it 'records nothing and calls back nothing without active client' => sub {
    my $called = !!0;
    Sentry::SDK->configure_scope(sub ($) { $called = !!1 });
    Sentry::SDK->add_breadcrumb({ message => 'lost' });
    Sentry::SDK->get_current_scope->add_breadcrumb({ message => 'lost' });

    is_deeply [
      $called,
      [
        map { $_->breadcrumbs } Sentry::SDK->get_isolation_scope,
        Sentry::SDK->get_current_scope
      ]
      ],
      [!!0, [[], []]];
  };

  it 'get_current_span() falls back to the isolation scope' => sub {
    my ($current, $isolation) = map { Sentry::Tracing::Span->new } 1, 2;
    Sentry::SDK->get_isolation_scope->set_span($isolation);
    my $from_isolation = Sentry::SDK->get_current_span;
    Sentry::SDK->get_current_scope->set_span($current);

    is_deeply [$from_isolation, Sentry::SDK->get_current_span],
      [$isolation, $current];
  };

  it 'add_breadcrumb() passes the hint to before_breadcrumb' => sub {
    bind_client(Sentry::Client->new(
      options => {
        before_breadcrumb => sub ($crumb, $hint) {
          return { $crumb->%*, hinted => $hint->{value} };
        }
      }
    ));

    Sentry::SDK->add_breadcrumb({ message => 'crumb', timestamp => 1 },
      { value => 42 });

    is_deeply(
      Sentry::SDK->get_isolation_scope->breadcrumbs,
      [{ message => "crumb", timestamp => 1, hinted => 42 }]
    );
  };

  describe 'start_span()' => sub {
    before each => sub {
      logger->active_contexts([]);    # enabled by tests before
      Sentry::SDK->init({
        dsn => 'https://key@example.com/1', traces_sample_rate => 1 });
    };

    it 'starts a root span if no span is active, sampled with the options' =>
      sub {
        my $span = Sentry::SDK->start_span(
          { name => 'resize', attributes => { 'sentry.op' => 'task' } });

        is_deeply [
          ref $span,          $span->get_name,        $span->get_attributes,
          $span->sample_rate, $span->sampling_method, $span->is_root_span
        ],
        [
          'Sentry::Tracing::Span', 'resize',
          { 'sentry.op' => 'task', 'sentry.segment.name.source' => 'custom' },
          1, 'client_rate', !!1
        ];
      };

    it 'starts a child of the active span' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      my $span = Sentry::SDK->start_span({ name => 'resize' });

      is_deeply [
        ref $span,
        $span->get_name,
        $span->root_span == $root,
        "@{[ $span->parent_span_id ]}"
        ],
        ['Sentry::Tracing::Span', 'resize', !!1, "@{[ $root->span_id ]}"];
    };
  };

  describe 'new_trace()' => sub {
    it 'runs the code in a trace of its own, without span' => sub {
      Sentry::SDK->init({ dsn => 'https://key@example.com/1' });
      my $outer = Sentry::Scope->trace_id;
      my ($inner, $span) = Sentry::SDK->new_trace(sub ($scope) {
        return (Sentry::Scope->trace_id, Sentry::SDK->get_current_span);
      });

      is_deeply [$inner ne $outer, $span, Sentry::Scope->trace_id],
        [!!1, undef, $outer];
    };
  };
};

package Broken::Transport {
  use parent -norequire, 'Sentry::Transport';

  sub from_options  { die 'no queue configured' }
  sub send_envelope { }
}

runtests;
