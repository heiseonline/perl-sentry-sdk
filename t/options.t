use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Cwd            qw(getcwd);
use JSON::PP       ();
use Local::Mock    qw(stub);
use Local::Options qw(unset_options);
use Sentry::Options;
use Sentry::Transport::Memory;
use Sys::Hostname 'hostname';

sub normalized_with_warnings ($options) {
  my $normalized;
  my $stderr = stderr_of { $normalized = Sentry::Options->new($options) };
  return [$normalized, [split /\n/, $stderr]];
}

my $NO_FLAG
  = 'not a boolean or flag (true/false, t/f, yes/no, y/n, on/off, 1/0)';

my %DEFAULTS = (
  unset_options(),
  default_integrations        => 1,
  attach_stacktrace           => 0,
  auto_session_tracking       => 1,
  batch_flush_interval        => 5,
  enable_logs                 => 0,
  environment                 => 'production',
  http_timeout                => 2,
  ignore_errors               => [],
  ignore_spans                => [],
  group_by_context_line       => 1,
  include_local_variables     => 1,
  include_source_context      => 1,
  max_attachment_size         => 20 * 1024 * 1024,
  max_breadcrumbs             => 100,
  max_value_length            => 8192,
  normalize_depth             => 10,
  normalize_max_breadth       => 1000,
  project_root                => getcwd(),
  sample_rate                 => 1,
  send_client_reports         => 1,
  shutdown_timeout            => 2,
  server_name                 => hostname(),
  transport_compression_level => 6,
  transport_queue_size        => 100,
  trust_incoming_sampling     => 1,

  db_query_source_threshold_ms => 100,
  enable_backpressure_handling => 1,
  enable_db_query_source       => 1,
);

describe 'Sentry::Options' => sub {
  describe 'accessors' => sub {
    my $options = Sentry::Options->new({ traces_sample_rate => 0.25 });

    # _metadata is the SDK's
    it 'read every option' => sub {
      my @names = grep { !/\A_/ } keys $options->%*;
      is_deeply {
        map { ($_ => $options->$_) } @names
      }, { map { ($_ => $options->{$_}) } @names };
    };

    it 'die on a misspelled name' => sub {
      ok !eval { $options->traces_sample_rat; 1 };
      like $@, qr/\ACan't locate object method "traces_sample_rat"/;
    };

    it 'set nothing' => sub {
      ok !eval { $options->traces_sample_rate(1); 1 };
      is_deeply [$@ =~ /\A(Too many arguments)/,
        $options->traces_sample_rate], ['Too many arguments', 0.25];
    };
  };

  it 'fills in defaults' => sub {
    is_deeply normalized_with_warnings({
      dsn => 'https://key@example.com/1' }),
      [{ %DEFAULTS, dsn => 'https://key@example.com/1' }, []];
  };

  # Like sentry-python, which raises a TypeError; but per CGI request once
  # would be too often
  it 'drops unknown options and warns once per process' => sub {
    my @results
      = map { normalized_with_warnings({ custom_option => [1] }) } 1 .. 2;

    is_deeply \@results,
      [
        [
          \%DEFAULTS,
          ['[Sentry] WARNING: Ignoring unknown option custom_option']
        ],
        [\%DEFAULTS, []],
      ];
  };

  it 'treats an empty DSN as none, without warning' => sub {
    is_deeply normalized_with_warnings({ dsn => '' }), [\%DEFAULTS, []];
  };

  it 'is immutable and dies on unknown names' => sub {
    my $options = Sentry::Options->new({ release => '1' });
    my @errors  = map {
      my $code = $_;
      eval { $code->(); 1 } ? undef : $@ =~ s/ at .*//sr;
    } sub { $options->{release} = '2' }, sub { $options->{relase} };

    is_deeply [$options->{release}, @errors],
      [
        '1',
        'Modification of a read-only value attempted',
        q{Attempt to access disallowed key 'relase' in a restricted hash}
      ];
  };

  # Shared by all code of the client, which derives objects from them once
  it 'is immutable deep inside, as copies of what was given' => sub {
    my %given = (
      in_app_include => ['My::App'],
      _metadata      => { sdk => { packages => [{ name => 'mine' }] } },
    );
    my $options = Sentry::Options->new(\%given);
    push $given{in_app_include}->@*, 'Other';
    my @errors = map {
      my $code = $_;
      eval { $code->(); 1 } ? undef : $@ =~ s/ at .*//sr;
      } sub { push $options->{in_app_include}->@*, 'Other' },
      sub { $options->{in_app_include}[0]                 = 'Other' },
      sub { $options->{_metadata}{sdk}{packages}[0]{name} = 'other' },
      sub { $options->{_metadata}{other}                  = 1 };

    is_deeply [$options->{in_app_include}, $options->sdk_metadata, @errors],
      [
        ['My::App'],
        { packages => [{ name => 'mine' }] },
        ('Modification of a read-only value attempted') x 3,
        q{Attempt to access disallowed key 'other' in a restricted hash},
      ];
  };

  it 'refuses metadata that contains itself' => sub {
    my %metadata = (sdk => { name => 'x' });
    $metadata{sdk}{again} = \%metadata;

    is_deeply normalized_with_warnings({ _metadata => \%metadata }),
      [
        \%DEFAULTS,
        [
          '[Sentry] WARNING: Ignoring invalid option _metadata: contains itself'
        ]
      ];
  };

  it 'leaves server_name empty if the host name is unknown' => sub {
    stub('Sys::Hostname', 'hostname', sub { die "Cannot get host name\n" });

    is_deeply normalized_with_warnings({}),
      [{ %DEFAULTS, server_name => undef }, []];
  };

  it 'keeps valid values' => sub {
    my $callback = sub { };
    my %options  = (
      before_breadcrumb       => $callback,
      before_send             => $callback,
      before_send_span        => $callback,
      attach_stacktrace       => !!1,
      auto_session_tracking   => !!0,
      background_sender       => !!0,
      group_by_context_line   => !!0,
      include_local_variables => !!0,
      include_source_context  => !!0,
      source_context_exclude  => ['conf',       qr/Secrets\.pm\z/],
      pii_denylist            => ['birth_date', qr/\Aphone/],
      ignore_errors           => ['My::Error',  qr/boom/],
      max_breadcrumbs         => 0,
      ignore_spans            => [
        'health', qr/^GET /,
        { name => 'db', attributes => { 'db.system' => 'mysql' } },
        { attributes => { 'sentry.op' => 'cache.get' } },
      ],
      max_value_length            => 100,
      normalize_depth             => 3,
      normalize_max_breadth       => 50,
      project_root                => '/srv/app',
      ca_certs                    => __FILE__,
      http_proxy                  => '',
      https_proxy                 => 'http://proxy.example.com:3128',
      http_timeout                => 0.5,
      batch_flush_interval        => 0.25,
      sample_rate                 => 0.5,
      server_name                 => 'web1',
      trace_propagation_targets   => ['example.com', qr/^https:/],
      traces_sample_rate          => 0,
      transport_compression_level => 0,
      shutdown_timeout            => 0,
      transport_queue_size        => 1,
    );

    is_deeply normalized_with_warnings({%options}),
      [{ %DEFAULTS, %options }, []];
  };

  it 'takes functions to trace with op and description only' => sub {
    my @functions = (
      { qualified_name => 'My::Job::run', op         => 'job' },
      { qualified_name => 'My::Job::run', descripton => 'typo' },
    );

    is_deeply [
      map { normalized_with_warnings({ functions_to_trace => [$_] }) }
        @functions
      ],
      [
        [
          {
            %DEFAULTS,
            functions_to_trace => [{ $functions[0]->%*, description => undef }]
          },
          []
        ],
        [
          \%DEFAULTS,
          [
              '[Sentry] WARNING: Ignoring invalid option functions_to_trace:'
            . ' unknown keys descripton for My::Job::run'
          ]
        ],
      ];
  };

  it 'wraps single patterns in a list' => sub {
    is_deeply normalized_with_warnings({
      ignore_errors => 'My::Error', trace_propagation_targets => qr/x/ }),
      [
        {
          %DEFAULTS,
          ignore_errors             => ['My::Error'],
          trace_propagation_targets => [qr/x/]
        },
        []
      ];
  };

  it 'drops filters of ignore_spans it cannot apply' => sub {
    is_deeply [
      map { normalized_with_warnings({ ignore_spans => [$_] }) }
        { nmae => 'typo' },
      {},
      { attributes => ['db.system'] },
      { attributes => { 'http.request.method' => [qr/GET/] } },
      ],
      [
        map { [
          \%DEFAULTS,
          ["[Sentry] WARNING: Ignoring invalid option ignore_spans: $_"]
        ] } 'unknown keys nmae in a filter of ignore_spans',
        'a filter of ignore_spans needs a name or attributes',
        'the attributes of a filter of ignore_spans are no hash',
        'lists in a filter of ignore_spans match equal lists, without regexes',
      ];
  };

  it 'falls back to the default for invalid values and warns' => sub {
    my $result = normalized_with_warnings({
      attach_stacktrace         => [],
      before_send               => 'not code',
      ignore_spans              => [[]],
      max_breadcrumbs           => -1,
      sample_rate               =>  2,
      ca_certs                  => '/no/such/ca.pem',
      https_proxy               => {},
      trace_propagation_targets => [{}],
      traces_sample_rate        => 'often',
    });

    $_ =~ s/'\(\K.*// for $result->[1]->@*;
    is_deeply $result,
      [
        \%DEFAULTS,
        [
          '[Sentry] WARNING: Ignoring invalid option attach_stacktrace: '
          . $NO_FLAG,
          '[Sentry] WARNING: Ignoring invalid option before_send: '
          . 'not a code reference',
          '[Sentry] WARNING: Ignoring invalid option ca_certs: '
          . 'not a readable file',
          '[Sentry] WARNING: Ignoring invalid option https_proxy: '
          . 'not a string',
          '[Sentry] WARNING: Ignoring invalid option ignore_spans: '
          . 'not a string or regex',
          '[Sentry] WARNING: Ignoring invalid option max_breadcrumbs: '
          . 'not a non-negative integer',
          '[Sentry] WARNING: Ignoring invalid option sample_rate: '
          . 'not a number between 0 and 1',
          '[Sentry] WARNING: Ignoring invalid option '
          . 'trace_propagation_targets: not a string or regex',
          '[Sentry] WARNING: Ignoring invalid option traces_sample_rate: '
          . 'not a number between 0 and 1',
        ]
      ];
  };

  it 'reads flags from the environment as sentry-python does' => sub {
    my @flags;
    my $stderr = stderr_of {
      for my $value (qw(1 true YES On t y 0 false No OFF f n maybe)) {
        local $ENV{SENTRY_SEND_DEFAULT_PII} = $value;
        push @flags, Sentry::Options->with_env({})->{send_default_pii};
      }
    };

    is_deeply [\@flags, $stderr], [[(!!1) x 6, (!!0) x 6, undef], ''];
  };

  # Perl's truth would turn "false" and "off" on
  they 'take native and JSON booleans and the words of sentry-python' => sub {
    my @given = (
      'false', 'OFF', 'No',  'f', 'n', '0', 0, '',  !!0, JSON::PP::false,
      'true',  'ON',  'Yes', 't', 'y', '1', 1, !!1, JSON::PP::true,
    );
    my @results = map {
      my $result = normalized_with_warnings({ send_default_pii => $_ });
      [$result->[0]{send_default_pii}, $result->[1]];
    } @given;

    is_deeply \@results, [([!!0, []]) x 10, ([!!1, []]) x 9];
  };

  they 'fall back to the default for other values' => sub {
    my %given = (
      include_source_context  => 'disabled',
      include_local_variables => 2,
      send_client_reports     => \0,
    );

    is_deeply normalized_with_warnings(\%given), [
      \%DEFAULTS,
      [
        map {
              "[Sentry] WARNING: Ignoring invalid option $_: "
            . 'not a boolean or flag (true/false, t/f, yes/no, y/n, on/off, 1/0)'
        } sort keys %given
      ]
    ];
  };

  it 'reports the invalid environment variables it ignores' => sub {
    local $ENV{SENTRY_SEND_DEFAULT_PII} = 'maybe';
    my @stderr = map {
      my $options = $_;
      stderr_of { Sentry::Options->report_invalid_env($options) };
    } {}, { send_default_pii => 0 };

    is_deeply \@stderr,
      [
          q{[Sentry] WARNING: Ignoring SENTRY_SEND_DEFAULT_PII 'maybe': }
        . qq{not a flag (true/false, t/f, yes/no, y/n, on/off, 1/0)\n},
        '',
      ];
  };

  it 'validates every documented option' => sub {
    my $result = normalized_with_warnings({
      background_sender           => [],
      batch_flush_interval        => 0,
      debug                       => {},
      dsn                         => 'sentry.example.com',
      disabled_integrations       => [{}],
      before_send_log             => 'drop',
      enable_logs                 => [],
      environment                 => [],
      event_scrubber              => 'scrub',
      functions_to_trace          => [{ qualified_name => 'run', op => 'x' }],
      http_timeout                => 0,
      in_app_include              => [undef],
      integrations                => ['My::Integration'],
      max_attachment_size         => '1.5',
      max_request_body_size       => 'huge',
      org_id                      => 'o1',
      pii_denylist                => [{}],
      send_default_pii            => 'yes',
      strict_trace_continuation   => {},
      transport_compression_level => 10,
      shutdown_timeout            => -1,
      source_context_exclude      => [[]],
      transport_queue_size        => 0,
      trust_incoming_sampling     => 'maybe',
    });

    is_deeply $result,
      [
        { %DEFAULTS, send_default_pii => 1 },
        [
          '[Sentry] WARNING: Ignoring invalid option background_sender: '
          . $NO_FLAG,
          '[Sentry] WARNING: Ignoring invalid option batch_flush_interval: '
          . 'not a positive number',
          '[Sentry] WARNING: Ignoring invalid option before_send_log: '
          . 'not a code reference',
          "[Sentry] WARNING: Ignoring invalid option debug: $NO_FLAG",
          '[Sentry] WARNING: Ignoring invalid option disabled_integrations: '
          . 'not a list of integration classes or objects',
          '[Sentry] WARNING: Ignoring invalid option dsn: '
          . 'not a DSN (https://<key>@<host>/<project id>)',
          '[Sentry] WARNING: Ignoring invalid option enable_logs: ' . $NO_FLAG,
          '[Sentry] WARNING: Ignoring invalid option environment: '
          . 'not a string',
          '[Sentry] WARNING: Ignoring invalid option event_scrubber: '
          . 'not an object with an event method',
          '[Sentry] WARNING: Ignoring invalid option functions_to_trace: '
          . 'qualified_name is no Package::function name',
          '[Sentry] WARNING: Ignoring invalid option http_timeout: '
          . 'not a positive number',
          '[Sentry] WARNING: Ignoring invalid option in_app_include: '
          . 'not a string or a list of strings',
          '[Sentry] WARNING: Ignoring invalid option integrations: '
          . 'not a list of integration objects',
          '[Sentry] WARNING: Ignoring invalid option max_attachment_size: '
          . 'not a positive integer',
          '[Sentry] WARNING: Ignoring invalid option max_request_body_size: '
          . 'not one of never, small, medium, always',
          '[Sentry] WARNING: Ignoring invalid option org_id: not a number',
          '[Sentry] WARNING: Ignoring invalid option pii_denylist: '
          . 'not a string or regex',
          '[Sentry] WARNING: Ignoring invalid option shutdown_timeout: '
          . 'not a non-negative number',
          '[Sentry] WARNING: Ignoring invalid option source_context_exclude: '
          . 'not a string or regex',
          '[Sentry] WARNING: Ignoring invalid option '
          . "strict_trace_continuation: $NO_FLAG",
          '[Sentry] WARNING: Ignoring invalid option '
          . 'transport_compression_level: not an integer from 0 to 9',
          '[Sentry] WARNING: Ignoring invalid option transport_queue_size: '
          . 'not a positive integer',
          '[Sentry] WARNING: Ignoring invalid option '
          . "trust_incoming_sampling: $NO_FLAG",
        ]
      ];
  };

  it 'takes a transport class or instance' => sub {
    my $transport = Sentry::Transport::Memory->new;
    my $result    = normalized_with_warnings({ transport => $transport });
    my @invalid
      = map { normalized_with_warnings({ transport => $_ })->[1][0] }
      'Sentry::DSN', 'No::Such::Transport', {};
    s/: \K(Can't locate No).*/$1/s for @invalid;

    is_deeply [
      $result,
      normalized_with_warnings({ transport => 'Sentry::Transport::Memory' }),
      \@invalid
      ],
      [
        [{ %DEFAULTS, transport => $transport },                  []],
        [{ %DEFAULTS, transport => 'Sentry::Transport::Memory' }, []],
        [
            '[Sentry] WARNING: Ignoring invalid option transport: '
          . 'not a Sentry::Transport',
          q{[Sentry] WARNING: Ignoring invalid option transport: Can't locate No},
          '[Sentry] WARNING: Ignoring invalid option transport: '
          . 'not a class name',
        ]
      ];
  };

  # After the test above: the logger suppresses repeated warnings
  it 'rejects NaN rates, which compare false with everything' => sub {
    is_deeply [map { normalized_with_warnings({ $_ => 'nan' })->[0]{$_} }
        qw(sample_rate traces_sample_rate)], [1, undef];
  };
};

runtests;
