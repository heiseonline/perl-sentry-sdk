use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Cwd qw(getcwd);
use JSON::PP ();
use Local::Mock qw(stub);
use Local::Options qw(unset_options);
use Sentry::Integration::Base;
use Sentry::Integration::Logging;
use Sentry::Options;
use Sentry::Transport::Memory;
use Sys::Hostname 'hostname';

package My::App::Logging {
  use parent -norequire, 'Sentry::Integration::Logging';
  sub install($self) {}
}

package My::App::Other {
  use parent -norequire, 'Sentry::Integration::Base';
  sub install($self) {}
}

# Sends nothing: it does not implement send_envelope
package My::App::IncompleteTransport {
  use parent -norequire, 'Sentry::Transport';
  sub flush($self, $timeout = undef) {
    1;
  }
}

sub normalized_with_warnings($options) {
  my $normalized;
  my $stderr = stderr_of { $normalized = Sentry::Options->new($options) };
  return [$normalized, [split /\n/, $stderr]];
}

# The message an init with invalid options dies with, without the place
sub error_of($options) {
  my $error = dies { Sentry::Options->new($options) };
  return defined $error ? $error =~ s/ at \S+ line \d+\.\n\z//r : undef;
}

my $NO_FLAG =
  'not a boolean or flag (true/false, t/f, yes/no, y/n, on/off, 1/0)';

my %DEFAULTS = (
  unset_options(),
  default_integrations => !!1,
  attach_stacktrace => !!0,
  auto_session_tracking => !!1,
  batch_flush_interval => 5,
  capture_failed_requests => !!1,
  context_tags => [],
  enable_logs => [],
  failed_request_status_codes => [[500, 599]],
  environment => 'production',
  http_timeout => 2,
  ignore_errors => [],
  ignore_spans => [],
  group_by_context_line => !!1,
  include_local_variables => !!1,
  include_source_context => !!1,
  max_attachment_size => 20 * 1024 * 1024,
  max_breadcrumbs => 100,
  max_value_length => 8192,
  normalize_depth => 10,
  normalize_max_breadth => 1000,
  project_root => getcwd(),
  propagate_traceparent => !!0,
  sample_rate => 1,
  send_client_reports => !!1,
  shutdown_timeout => 2,
  server_name => hostname(),
  trace_health_checks => !!0,
  trace_ignore_status_codes => [],
  trace_options_requests => !!0,
  transport_compression_level => 6,
  transport_queue_size => 100,
  trust_incoming_sampling => !!1,

  db_query_source_threshold_ms => 100,
  enable_backpressure_handling => !!1,
  enable_db_query_source => !!1,
  enable_http_request_source => !!1,
  http_request_source_threshold_ms => 100,
  template_span_min_duration_ms => 1,
);

describe 'Sentry::Options' => sub {
  describe 'accessors' => sub {
    my $options = Sentry::Options->new({ traces_sample_rate => 0.25 });

    # _metadata is the SDK's
    it 'read every option' => sub {
      my @names = grep { !/\A_/ } keys $options->%*;
      is_deeply { map { ($_ => $options->$_) } @names },
        { map { ($_ => $options->{$_}) } @names };
    };

    it 'die on a misspelled name' => sub {
      ok !eval {
        $options->traces_sample_rat;
        1;
      };
      like $@, qr/\ACan't locate object method "traces_sample_rat"/;
    };

    it 'set nothing' => sub {
      ok !eval {
        $options->traces_sample_rate(1);
        1;
      };
      is_deeply [$@ =~ /\A(\S+ is read-only)/, $options->traces_sample_rate],
        ['Sentry::Options->traces_sample_rate is read-only', 0.25];
    };
  };

  it 'fills in defaults' => sub {
    is_deeply
      normalized_with_warnings({
        dsn => 'https://key@example.com/1',
      }),
      [{ %DEFAULTS, dsn => 'https://key@example.com/1' }, []];
  };

  # Once per CGI request would be too often
  it 'drops unknown options and warns once per process' => sub {
    my @results =
      map { normalized_with_warnings({ custom_option => [1] }) } 1 .. 2;

    is_deeply \@results, [
      [\%DEFAULTS, ['[Sentry] WARNING: Ignoring unknown option custom_option']],
      [\%DEFAULTS, []],
    ];
  };

  # It turns the SDK off on purpose, see Sentry::SDK->init
  it 'keeps an empty DSN, without warning' => sub {
    is_deeply normalized_with_warnings({ dsn => '' }), [
      { %DEFAULTS, dsn => '' },
      [],
    ];
  };

  it 'tells why a DSN is invalid' => sub {
    is_deeply
      [
        map { error_of({ dsn => $_ }) }
          'https://example.com/1',
          'https://key@example.com/sentry',
      ],
      [
        q{Invalid option dsn, 'https://example.com/1': not a DSN} .
          ' (https://<key>@<host>/<project id>): no public key',
        q{Invalid option dsn, 'https://key@example.com/sentry': not a DSN} .
          ' (https://<key>@<host>/<project id>): no project id',
      ];
  };

  it 'keeps the DSN as given, and parsed beside it' => sub {
    my $options = Sentry::Options->new({ dsn => 'https://key@example.com/1' });

    is_deeply
      [
        $options->dsn,
        $options->parsed_dsn->to_string,
        Sentry::Options->new({ dsn => '' })->parsed_dsn,
      ],
      ['https://key@example.com/1', 'https://key@example.com/1', undef];
  };

  it 'is immutable and dies on unknown names' => sub {
    my $options = Sentry::Options->new({ release => '1' });
    my @errors = map {
      my $code = $_;
      eval {
        $code->();
        1;
      }
        ? undef
        : $@ =~ s/ at .*//sr;
    } sub { $options->{release} = '2' }, sub { $options->{relase} };

    is_deeply [$options->{release}, @errors],
      [
        '1',
        'Modification of a read-only value attempted',
        q{Attempt to access disallowed key 'relase' in a restricted hash},
      ];
  };

  # Shared by all code of the client, which derives objects from them once
  it 'is immutable deep inside, as copies of what was given' => sub {
    my %given = (
      in_app_include => ['My::App'],
      _metadata => { sdk => { packages => [{ name => 'mine' }] } },
    );
    my $options = Sentry::Options->new(\%given);
    push $given{in_app_include}->@*, 'Other';
    my @errors = map {
      my $code = $_;
      eval {
        $code->();
        1;
      }
        ? undef
        : $@ =~ s/ at .*//sr;
    } sub { push $options->{in_app_include}->@*, 'Other' },
      sub { $options->{in_app_include}[0] = 'Other' },
      sub { $options->sdk_metadata->{packages}[0]{name} = 'other' },
      sub { $options->sdk_metadata->{other} = 1 };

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

    is error_of({ _metadata => \%metadata }),
      'Invalid option _metadata, a HASH reference: contains itself';
  };

  it 'leaves server_name empty if the host name is unknown' => sub {
    stub('Sys::Hostname', 'hostname', sub { die "Cannot get host name\n" });

    is_deeply normalized_with_warnings({}), [
      { %DEFAULTS, server_name => undef },
      [],
    ];
  };

  it 'keeps valid values' => sub {
    my $callback = sub {};
    my %options = (
      before_breadcrumb => $callback,
      before_send => $callback,
      before_send_span => $callback,
      attach_stacktrace => !!1,
      auto_session_tracking => !!0,
      background_sender => !!0,
      group_by_context_line => !!0,
      include_local_variables => !!0,
      include_source_context => !!0,
      source_context_exclude => ['conf', qr/Secrets\.pm\z/],
      pii_denylist => ['birth_date', qr/\Aphone/],
      ignore_errors => ['My::Error', qr/boom/],
      max_breadcrumbs => 0,
      ignore_spans => [
        'health',
        qr/^GET /,
        { name => 'db', attributes => { 'db.system' => 'mysql' } },
        { attributes => { 'sentry.op' => 'cache.get' } },
      ],
      max_value_length => 100,
      normalize_depth => 3,
      normalize_max_breadth => 50,
      project_root => '/srv/app',
      ca_certs => __FILE__,
      http_proxy => '',
      https_proxy => 'http://proxy.example.com:3128',
      http_timeout => 0.5,
      batch_flush_interval => 0.25,
      sample_rate => 0.5,
      server_name => 'web1',
      trace_propagation_targets => ['example.com', qr/^https:/],
      trace_health_checks => !!1,
      trace_ignore_status_codes => [404, [500, 599], [301, 301]],
      trace_options_requests => !!1,
      traces_sample_rate => 0,
      context_tags => ['request_id', 'tenant'],
      transport_compression_level => 0,
      shutdown_timeout => 0,
      transport_queue_size => 1,
    );

    is_deeply normalized_with_warnings({ %options }), [
      { %DEFAULTS, %options },
      [],
    ];
  };

  it 'takes functions to trace with op and description only' => sub {
    my @functions = (
      { qualified_name => 'My::Job::run', op => 'job' },
      { qualified_name => 'My::Job::run', descripton => 'typo' },
    );

    is_deeply
      [
        normalized_with_warnings({ functions_to_trace => [$functions[0]] }),
        error_of({ functions_to_trace => [$functions[1]] }),
      ],
      [
        [
          {
            %DEFAULTS,
            functions_to_trace => [{ $functions[0]->%*, description => undef }],
          },
          [],
        ],
        'Invalid option functions_to_trace, an ARRAY reference: ' .
          'unknown keys descripton for My::Job::run',
      ];
  };

  it 'wraps single patterns in a list' => sub {
    is_deeply
      normalized_with_warnings({
        ignore_errors => 'My::Error',
        trace_propagation_targets => qr/x/,
      }),
      [
        {
          %DEFAULTS,
          ignore_errors => ['My::Error'],
          trace_propagation_targets => [qr/x/],
        },
        [],
      ];
  };

  it 'refuses filters of ignore_spans it cannot apply' => sub {
    is_deeply
      [
        map { error_of({ ignore_spans => [$_] }) }
          { nmae => 'typo' },
          {},
          { attributes => ['db.system'] },
          { attributes => { 'http.request.method' => [qr/GET/] } },
      ],
      [
        map { "Invalid option ignore_spans, an ARRAY reference: $_" }
          'unknown keys nmae in a filter of ignore_spans',
          'a filter of ignore_spans needs a name or attributes',
          'the attributes of a filter of ignore_spans are no hash',
          'lists in a filter of ignore_spans match equal lists, without regexes',
      ];
  };

  # Spec: telemetry/traces/#traceignorestatuscodes, integers and inclusive
  # ranges as pairs
  it 'refuses status codes it cannot match' => sub {
    is_deeply
      [
        map { error_of({ trace_ignore_status_codes => $_ }) }
          404,
          [99],
          [600],
          [404.5],
          [[500]],
          [[500, 599, 600]],
          [[599, 500]],
          [undef],
      ],
      [
        q{Invalid option trace_ignore_status_codes, '404': } .
          'not a list of HTTP status codes and ranges [from, to]',
        (
          map {
            'Invalid option trace_ignore_status_codes, an ARRAY reference: ' .
              'not a list of HTTP status codes and ranges [from, to]'
          } 1 .. 7
        ),
      ];
  };

  # A misconfigured SDK must not run on as if configured
  it 'dies on invalid values, naming option, value and what it takes' => sub {
    is
      error_of({
        attach_stacktrace => [],
        before_send => 'not code',
        ignore_spans => [[]],
        max_breadcrumbs => -1,
        sample_rate => 2,
        ca_certs => '/no/such/ca.pem',
        https_proxy => {},
        trace_propagation_targets => [{}],
        traces_sample_rate => 'often',
        max_request_body_size => 'never',
      }),
      join "\n",
        "Invalid option attach_stacktrace, an ARRAY reference: $NO_FLAG",
        q{Invalid option before_send, 'not code': not a code reference},
        q{Invalid option ca_certs, '/no/such/ca.pem': not a readable file},
        'Invalid option https_proxy, a HASH reference: not a string',
        'Invalid option ignore_spans, an ARRAY reference: ' .
          'not a string or regex',
        q{Invalid option max_breadcrumbs, '-1': not a non-negative integer},
        q{Invalid option max_request_body_size, 'never': } .
          'not one of none, small, medium, always',
        q{Invalid option sample_rate, '2': not a number between 0 and 1},
        'Invalid option trace_propagation_targets, an ARRAY reference: ' .
          'not a string or regex',
        q{Invalid option traces_sample_rate, 'often': } .
          'not a number between 0 and 1';
  };

  it 'reads flags from the environment' => sub {
    my @flags;
    my $stderr = stderr_of {
      for my $value (qw(1 true YES On t y 0 false No OFF f n)) {
        local $ENV{SENTRY_SEND_DEFAULT_PII} = $value;
        push @flags, Sentry::Options->for_init({})->send_default_pii;
      }
    };

    is_deeply [\@flags, $stderr], [[(!!1) x 6, (!!0) x 6], ''];
  };

  # Compared at every request by CGI::Application::Plugin::Sentry
  it 'tells the variables it would apply, unparsed' => sub {
    local $ENV{SENTRY_RELEASE} = '1.0';
    local $ENV{SENTRY_ENVIRONMENT} = 'staging';
    local $ENV{SENTRY_TRACES_SAMPLE_RATE} = 'often';
    local $ENV{SENTRY_DIST} = '';
    local $ENV{SENTRY_DEBUG} = 1; # the logger's, of no option
    local @ENV{qw(SENTRY_DSN SENTRY_SEND_IN_TESTS)} = (q{}, q{});

    is_deeply(Sentry::Options->env_values({ environment => 'given' }), {
      SENTRY_RELEASE => '1.0',
      SENTRY_TRACES_SAMPLE_RATE => 'often',
    });
  };

  # An application turns logs on or off in its code, whatever the host says
  it 'reads enable_logs from the environment unless it is given' => sub {
    local $ENV{SENTRY_ENABLE_LOGS} = 'MojoLog, Log4perl';
    local $ENV{SENTRY_SEND_IN_TESTS} = '';

    is_deeply [map { Sentry::Options->for_init($_) } {}, { enable_logs => [] }],
      [
        { %DEFAULTS, enable_logs => ['Log4perl', 'MojoLog'] },
        { %DEFAULTS, enable_logs => [] },
      ];
  };

  it 'reads no integration from a SENTRY_ENABLE_LOGS that turns logs off' => sub {
    my @given;
    for my $value ('false', '0', 'OFF', ' , ') {
      local $ENV{SENTRY_ENABLE_LOGS} = $value;
      push @given, Sentry::Options->for_init({})->{enable_logs};
    }
    is_deeply \@given, [[], [], [], []];
  };

  # Spec: telemetry/logs/#auto-emitted-logs (an opt-in per integration)
  it 'takes the logging integrations to send logs of for enable_logs' => sub {
    my @given = (
      [],
      ['Log4perl'],
      ['MojoLog', 'Log4perl', 'MojoLog'],
      0,
      '',
      'false',
      undef,
    );
    is_deeply
      [
        map {
          normalized_with_warnings({ enable_logs => $_ })->[0]{enable_logs}
        } @given,
      ],
      [[], ['Log4perl'], ['Log4perl', 'MojoLog'], [], [], [], []];
  };

  it 'refuses enable_logs that turns on what it does not name' => sub {
    my $valid = 'a list of logging integrations (Log4perl, MojoLog)';
    is_deeply
      [
        map { error_of({ enable_logs => $_ }) }
          1,
          JSON::PP::true,
          'Log4perl',
          ['Logging'],
          ['Sentry::Integration::Log4perl'],
          [undef, ''],
      ],
      [
        "Invalid option enable_logs, '1': $valid, not a flag",
        "Invalid option enable_logs, a JSON::PP::Boolean object: $valid, not a flag",
        "Invalid option enable_logs, 'Log4perl': $valid, not a string: use ['Log4perl']",
        qq{Invalid option enable_logs, an ARRAY reference: $valid; unknown: 'Logging'},
        'Invalid option enable_logs, an ARRAY reference: ' .
          qq{$valid; unknown: 'Sentry::Integration::Log4perl'},
        qq{Invalid option enable_logs, an ARRAY reference: $valid; unknown: undef, ''},
      ];
  };

  # An application's own logging integration, configured in integrations
  describe 'with own logging integrations' => sub {
    my %integrations = (integrations => [
      My::App::Logging->new,
      My::App::Other->new,
    ]);

    it 'takes their class names' => sub {
      is_deeply
        normalized_with_warnings({
          %integrations,
          enable_logs => ['My::App::Logging', 'Log4perl'],
        })->[0]{enable_logs},
        ['Log4perl', 'My::App::Logging'];
    };

    it 'refuses classes that are no configured logging integration' => sub {
      my $valid = 'a list of logging integrations (Log4perl, MojoLog)';
      is_deeply
        [
          error_of({ %integrations, enable_logs => ['My::App::Other'] }),
          error_of({ enable_logs => ['My::App::Logging'] }),
        ],
        [
          'Invalid option enable_logs, an ARRAY reference: a list of logging ' .
            q{integrations (Log4perl, MojoLog, My::App::Logging); } .
            q{unknown: 'My::App::Other'},
          'Invalid option enable_logs, an ARRAY reference: ' .
            qq{$valid; unknown: 'My::App::Logging'},
        ];
    };
  };

  it 'refuses SENTRY_ENABLE_LOGS that turns on what it does not name' => sub {
    my @errors;
    for my $value ('yes', 'Log4perl,Nope') {
      local $ENV{SENTRY_ENABLE_LOGS} = $value;
      push @errors,
        eval {
          Sentry::Options->for_init({});
          1;
        }
          ? undef
          : $@;
    }
    my $valid = 'a list of logging integrations (Log4perl, MojoLog)';

    is_deeply [map { s/ at .*//sr } @errors],
      [
        "Invalid SENTRY_ENABLE_LOGS 'yes': $valid, not a flag",
        "Invalid SENTRY_ENABLE_LOGS 'Log4perl,Nope': $valid; unknown: 'Nope'",
      ];
  };

  it 'knows every logging integration for enable_logs' => sub {
    require Sentry::Internal::Integration;
    my @logging = grep {
      eval "require $_; 1" or die $@;
      $_->isa('Sentry::Integration::Logging');
    } Sentry::Internal::Integration->default_classes;

    is_deeply [sort map { s/\ASentry::Integration:://r } @logging],
      [Sentry::Options::LOGGING_INTEGRATIONS];
  };

  # Perl's truth would turn "false" and "off" on
  they 'take native and JSON booleans and flag words' => sub {
    my @given = (
      'false',
      'OFF',
      'No',
      'f',
      'n',
      '0',
      0,
      '',
      !!0,
      JSON::PP::false,
      'true',
      'ON',
      'Yes',
      't',
      'y',
      '1',
      1,
      !!1,
      JSON::PP::true,
    );
    my @results = map {
      my $result = normalized_with_warnings({ send_default_pii => $_ });
      [$result->[0]{send_default_pii}, $result->[1]];
    } @given;

    is_deeply \@results, [([!!0, []]) x 10, ([!!1, []]) x 9];
  };

  they 'are refused as other values' => sub {
    is
      error_of({
        include_source_context => 'disabled',
        include_local_variables => 2,
        send_client_reports => \0,
      }),
      join "\n",
        "Invalid option include_local_variables, '2': $NO_FLAG",
        "Invalid option include_source_context, 'disabled': $NO_FLAG",
        "Invalid option send_client_reports, a SCALAR reference: $NO_FLAG";
  };

  # The spec says nothing of invalid values of environment variables:
  # they are refused like options, unless an option takes precedence
  it 'dies on invalid environment variables it would take' => sub {
    local $ENV{SENTRY_ENABLE_LOGS} = 'sometimes';
    local $ENV{SENTRY_SEND_DEFAULT_PII} = 'maybe';
    local $ENV{SENTRY_TRACES_SAMPLE_RATE} = 'often';
    my @errors = map {
      my $given = $_;
      my $error = dies { Sentry::Options->for_init($given) };
      defined $error ? $error =~ s/ at \S+ line \d+\.\n\z//r : undef;
    } {},
      { enable_logs => [], send_default_pii => 0, traces_sample_rate => 0.5 };

    is_deeply \@errors, [
      join(
        "\n",
        q{Invalid SENTRY_ENABLE_LOGS 'sometimes': } .
          q{a list of logging integrations (Log4perl, MojoLog); unknown: 'sometimes'},
        q{Invalid SENTRY_SEND_DEFAULT_PII 'maybe': } .
          'not a flag (true/false, t/f, yes/no, y/n, on/off, 1/0)',
        q{Invalid SENTRY_TRACES_SAMPLE_RATE 'often': } .
          'not a number between 0 and 1',
      ),
      undef,
    ];
  };

  # Sentry strips what it does not take from every event
  it 'dies on a release or environment Sentry does not take' => sub {
    local $ENV{SENTRY_RELEASE} = '..';
    local $ENV{SENTRY_ENVIRONMENT} = 'None';
    my $for_init = dies { Sentry::Options->for_init({}) };

    is_deeply
      [
        error_of({ release => 'deploy/2', environment => 'x' x 65 }),
        $for_init =~ s/ at \S+ line \d+\.\n\z//r,
        error_of({ release => '', environment => 'my env' }),
      ],
      [
        join(
          "\n",
          q{Invalid option environment, '} .
            ('x' x 65) .
            q{': not an} .
            ' environment Sentry takes: too long',
          q{Invalid option release, 'deploy/2': not a release Sentry takes:} .
            ' contains a control character, slash or backslash',
        ),
        join(
          "\n",
          q{Invalid SENTRY_ENVIRONMENT 'None': not an environment Sentry} .
            ' takes: a name Sentry reserves',
          q{Invalid SENTRY_RELEASE '..': not a release Sentry takes:} .
            ' a name Sentry reserves',
        ),
        undef,
      ];
  };

  # https://develop.sentry.dev/sdk/foundations/processing/batch-processor/:
  # at most 30 seconds, as the backend's span buffer groups spans within 60
  it 'limits batch_flush_interval to 30 seconds' => sub {
    is_deeply
      [map { error_of({ batch_flush_interval => $_ }) } 30, 0.5, 30.5, 0],
      [
        undef,
        undef,
        map {
          "Invalid option batch_flush_interval, '$_': not a number of seconds above 0, at most 30"
        } 30.5, 0,
      ];
  };

  it 'validates every documented option' => sub {
    is
      error_of({
        background_sender => [],
        batch_flush_interval => 0,
        debug => {},
        dsn => 'sentry.example.com',
        disabled_integrations => [{}],
        before_send_log => 'drop',
        enable_logs => {},
        environment => [],
        event_scrubber => 'scrub',
        functions_to_trace => [{ qualified_name => 'run', op => 'x' }],
        http_timeout => 0,
        in_app_include => [undef],
        integrations => ['My::Integration'],
        max_attachment_size => '1.5',
        max_request_body_size => 'huge',
        org_id => 'o1',
        pii_denylist => [{}],
        strict_trace_continuation => {},
        transport_compression_level => 10,
        shutdown_timeout => -1,
        source_context_exclude => [[]],
        transport_queue_size => 0,
        trust_incoming_sampling => 'maybe',
      }),
      join "\n",
        "Invalid option background_sender, an ARRAY reference: $NO_FLAG",
        q{Invalid option batch_flush_interval, '0': } .
          'not a number of seconds above 0, at most 30',
        q{Invalid option before_send_log, 'drop': not a code reference},
        "Invalid option debug, a HASH reference: $NO_FLAG",
        'Invalid option disabled_integrations, an ARRAY reference: ' .
          'not a list of integration classes or objects',
        q{Invalid option dsn, 'sentry.example.com': } .
          'not a DSN (https://<key>@<host>/<project id>): not http or https',
        'Invalid option enable_logs, a HASH reference: ' .
          'a list of logging integrations (Log4perl, MojoLog)',
        'Invalid option environment, an ARRAY reference: not a string',
        q{Invalid option event_scrubber, 'scrub': } .
          'not an object with an event method',
        'Invalid option functions_to_trace, an ARRAY reference: ' .
          'qualified_name is no Package::function name',
        q{Invalid option http_timeout, '0': not a positive number},
        'Invalid option in_app_include, an ARRAY reference: ' .
          'not a string or a list of strings',
        'Invalid option integrations, an ARRAY reference: ' .
          'not a list of integration objects',
        q{Invalid option max_attachment_size, '1.5': not a positive integer},
        q{Invalid option max_request_body_size, 'huge': } .
          'not one of none, small, medium, always',
        q{Invalid option org_id, 'o1': not a number},
        'Invalid option pii_denylist, an ARRAY reference: ' .
          'not a string or regex',
        q{Invalid option shutdown_timeout, '-1': not a non-negative number},
        'Invalid option source_context_exclude, an ARRAY reference: ' .
          'not a string or regex',
        "Invalid option strict_trace_continuation, a HASH reference: $NO_FLAG",
        q{Invalid option transport_compression_level, '10': } .
          'not an integer from 0 to 9',
        q{Invalid option transport_queue_size, '0': not a positive integer},
        "Invalid option trust_incoming_sampling, 'maybe': $NO_FLAG";
  };

  it 'takes a transport class or instance' => sub {
    my $transport = Sentry::Transport::Memory->new;
    my $result = normalized_with_warnings({ transport => $transport });
    my @invalid = map { error_of({ transport => $_ }) }
      'Sentry::DSN',
      'No::Such::Transport',
      {};
    s/: \K(Can't locate No).*/$1/s for @invalid;

    is_deeply
      [
        $result,
        normalized_with_warnings({ transport => 'Sentry::Transport::Memory' }),
        \@invalid,
      ],
      [
        [{ %DEFAULTS, transport => $transport }, []],
        [{ %DEFAULTS, transport => 'Sentry::Transport::Memory' }, []],
        [
          q{Invalid option transport, 'Sentry::DSN': not a Sentry::Transport},
          q{Invalid option transport, 'No::Such::Transport': Can't locate No},
          'Invalid option transport, a HASH reference: not a class name',
        ],
      ];
  };

  # Rather than at the first event, which would be lost
  it 'refuses a transport that does not implement send_envelope' => sub {
    is_deeply
      [
        map { error_of({ transport => $_ }) }
          'My::App::IncompleteTransport',
          My::App::IncompleteTransport->new,
      ],
      [
        (q{Invalid option transport, 'My::App::IncompleteTransport': } .
          'does not implement send_envelope'),
        ('Invalid option transport, a My::App::IncompleteTransport object: ' .
          'does not implement send_envelope'),
      ];
  };

  it 'refuses NaN rates, which compare false with everything' => sub {
    is_deeply
      [map { error_of({ $_ => 'nan' }) } qw(sample_rate traces_sample_rate)],
      [
        map { qq{Invalid option $_, 'nan': not a number between 0 and 1} } qw(
          sample_rate traces_sample_rate
        ),
      ];
  };
};

runtests;
