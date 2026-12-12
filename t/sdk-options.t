use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use Sentry::Integration::Base;
use Sentry::Options;
use Sentry::SDK;
use Sentry::Transport::Memory;

package My::Integration {
  use parent -norequire, 'Sentry::Integration::Base';
  sub setup_once ($self) { }
}

package My::Scrubber {
  sub new   ($class)        { bless {}, $class }
  sub event ($self, $event) {$event}
}

# Every option given to init, as the client then has it. A new option
# needs an example here (see the test of the examples themselves).
my $code        = sub { };
my $integration = My::Integration->new;
my $scrubber    = My::Scrubber->new;
my %EXAMPLES    = (
  dsn                   => ['https://key@example.com/1'],
  release               => ['my-app@1.0'],
  environment           => ['staging'],
  dist                  => ['7'],
  server_name           => ['web1'],
  debug                 => ['yes', !!1],
  auto_session_tracking => ['off', !!0],
  send_in_tests         => [1,     !!1],

  sample_rate                 => ['0.5', 0.5],
  before_send                 => [$code],
  ignore_errors               => ['My::Error', ['My::Error']],
  attach_stacktrace           => ['on',        !!1],
  include_source_context      => [0,           !!0],
  source_context_exclude      => [qr/Secrets/, [qr/Secrets/]],
  group_by_context_line       => ['false',     !!0],
  include_local_variables     => ['no',        !!0],
  project_root                => ['/srv/app'],
  in_app_include              => ['My::App', ['My::App']],
  in_app_exclude              => [['Vendor']],
  before_breadcrumb           => [$code],
  max_breadcrumbs             => ['5', 5],
  max_attachment_size         => [1024],
  capture_failed_requests     => ['n', !!0],
  failed_request_status_codes => [[[400, 499]]],
  failed_request_targets      => ['example.com', ['example.com']],

  traces_sample_rate            => [1],
  traces_sampler                => [$code],
  before_send_span              => [$code],
  ignore_spans                  => [['health']],
  trace_health_checks           => [1, !!1],
  trace_ignore_status_codes     => [[404]],
  trace_options_requests        => [1, !!1],
  template_span_min_duration_ms => [0],
  functions_to_trace            => [
    [{ qualified_name => 'My::App::run' }],
    [{ qualified_name => 'My::App::run', op => undef, description => undef }]
  ],
  enable_db_query_source           => [0, !!0],
  db_query_source_threshold_ms     => [50],
  enable_http_request_source       => ['off', !!0],
  http_request_source_threshold_ms => [20],
  trace_propagation_targets        => [qr/example/, [qr/example/]],
  propagate_traceparent            => [1,           !!1],
  org_id                           => [42,          '42'],
  strict_trace_continuation        => [1,           !!1],
  trust_incoming_sampling          => [0,           !!0],
  enable_backpressure_handling     => [0,           !!0],

  enable_logs          => [['Log4perl']],
  before_send_log      => [$code],
  before_send_metric   => [$code],
  batch_flush_interval => [2],
  context_tags         => ['request_id', ['request_id']],
  before_send_feedback => [$code],

  send_default_pii      => [1,       !!1],
  denylist              => ['token', ['token']],
  pii_denylist          => [['birth_date']],
  event_scrubber        => [$scrubber],
  max_request_body_size => ['small'],
  record_sql_params     => [1, !!1],

  max_value_length      => [100],
  normalize_depth       => [3],
  normalize_max_breadth => [50],

  integrations          => [[$integration]],
  default_integrations  => [0,              !!0],
  disabled_integrations => [[$integration], ['My::Integration']],

  transport                   => [Sentry::Transport::Memory->new],
  background_sender           => [0, !!0],
  http_timeout                => [0.5],
  shutdown_timeout            => [1],
  transport_queue_size        => [10],
  transport_compression_level => [0],
  send_client_reports         => [0, !!0],
  http_proxy                  => [''],
  https_proxy                 => ['http://proxy.example.com:3128'],
  ca_certs                    => [__FILE__],
);

# Every variable, as the client then has the option: valid, and invalid
# where the option refuses some strings
my %VARIABLES = (
  dsn                => ['https://env@example.com/2', undef, 'no DSN'],
  release            => ['my-app@2.0',                undef, 'a/b'],
  environment        => ['testing',                   undef, 'None'],
  dist               => ['8'],
  server_name        => ['web2'],
  send_in_tests      => ['yes',      !!1,          'sometimes'],
  sample_rate        => ['0.25',     0.25,         'often'],
  max_breadcrumbs    => ['3',        3,            'many'],
  traces_sample_rate => ['0.1',      0.1,          '2'],
  enable_logs        => ['Log4perl', ['Log4perl'], 'Syslog'],
  send_default_pii   => ['on',       !!1,          'maybe'],
);

# is_deeply takes !!1 for 1 and !!0 for '': whether a value is a native
# boolean, which perls before 5.36 cannot tell
use constant TELLS_BOOLEANS => defined &builtin::is_bool;

sub is_boolean ($value) {
  no warnings;    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return builtin::is_bool($value);
}

# The options of the client an init makes, with a transport of the test
# unless given
sub initialized_with (%options) {
  stderr_of {     # debug output
    Sentry::SDK->init({
      transport => Sentry::Transport::Memory->new, %options });
  };
  return Sentry::SDK->get_client->get_options;
}

describe 'init' => sub {
  after each => sub { Sentry::SDK->init({ dsn => '' }) };

  it 'has an example of every option' => sub {
    is_deeply [sort keys %EXAMPLES],
      [sort map { $_->name }
        grep { !$_->is_internal } Sentry::Options->declarations];
  };

  it 'has an example of every environment variable' => sub {
    is_deeply [sort keys %VARIABLES],
      [sort map { $_->name }
        grep { $_->variable } Sentry::Options->declarations];
  };

  it 'gives the client every option, as validated' => sub {
    my (%got, %expected);
    for my $name (sort keys %EXAMPLES) {
      my ($given, @normalized) = $EXAMPLES{$name}->@*;
      $got{$name}      = initialized_with($name => $given)->{$name};
      $expected{$name} = @normalized ? $normalized[0] : $given;
    }
    is_deeply \%got, \%expected;
  };

  it 'gives the client flags as native booleans, true and false' =>
    { skip => TELLS_BOOLEANS ? undef : 'perl before 5.36' } => sub {
      my (%got, %expected);
      for my $name (sort keys %EXAMPLES) {
        my ($given, @normalized) = $EXAMPLES{$name}->@*;
        next if !@normalized || !is_boolean($normalized[0]);
        my $value = initialized_with($name => $given)->{$name};
        $got{$name}      = [$value, is_boolean($value)];
        $expected{$name} = [$normalized[0], !!1];
      }
      my %values = map { ($_->[0] => 1) } values %expected;
      is_deeply [\%got, [sort keys %values]], [\%expected, ['', 1]];
    };

  it 'reads every environment variable, as validated' => sub {
    my (%got, %expected);
    for my $name (sort keys %VARIABLES) {
      my ($value, $normalized) = $VARIABLES{$name}->@*;
      local $ENV{ 'SENTRY_' . uc $name } = $value;
      $got{$name}      = initialized_with()->{$name};
      $expected{$name} = $normalized // $value;
    }
    is_deeply \%got, \%expected;
  };

  it 'dies on invalid values of the variables, naming them' => sub {
    my (%got, %expected);
    for my $name (sort grep { defined $VARIABLES{$_}[2] } keys %VARIABLES) {
      my $variable = 'SENTRY_' . uc $name;
      my $value    = $VARIABLES{$name}[2];
      local $ENV{$variable} = $value;
      my $error = (dies { initialized_with() }) // '';
      $got{$name}      = $error =~ /\AInvalid \Q$variable '$value'\E: \S/;
      $expected{$name} = !!1;
    }
    is_deeply \%got, \%expected;
  };

  it 'takes the option given over the variable' => sub {
    local $ENV{SENTRY_SAMPLE_RATE} = 'often';

    is initialized_with(sample_rate => 0.75)->sample_rate, 0.75;
  };
};

runtests;
