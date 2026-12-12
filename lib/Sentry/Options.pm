package Sentry::Options;
use Sentry::Internal::Base;

use Carp                                   ();
use Cwd                                    ();
use Hash::Util                             qw(lock_hashref);
use Hash::Util::FieldHash                  qw(fieldhash);
use List::Util                             qw(any uniq);
use Scalar::Util                           qw(blessed refaddr);
use Sentry::Env                            ();
use Sentry::DSN                            ();
use Sentry::Internal::ApiAttribute         qw(parse_environment parse_release);
use Sentry::Internal::Logger               qw(logger);
use Sentry::Internal::Process              ();
use Sentry::Internal::Release              ();
use Sentry::Internal::StatusCodes          ();
use Sentry::Internal::Tracing::IgnoreSpans ();
use Sentry::Transport                      ();
use Sys::Hostname                          ();
use Sentry::Internal::Try                  qw(try_catch);
use Sentry::Internal::Value qw(described is_finite_number is_fraction);
use Sub::Util               qw(set_subname);

# Unknown options die (with debug) where init was called
our @CARP_NOT = qw(Sentry::SDK Sentry::Client);

# Options are validated once at init, which dies on invalid values: a
# misconfigured SDK must not run on as if configured, and the code reading
# options runs inside instrumented calls of the application, where it must
# not die. A validator returns the normalized value or dies with the reason.
# The validators that get all options given as well
use constant _WITH_OPTIONS => { enable_logs => 1 };

use constant _CALLBACKS => qw(before_breadcrumb before_send
  before_send_feedback before_send_log before_send_metric before_send_span
  traces_sampler);

my %VALIDATORS = (
  (map { ($_ => \&_code) } _CALLBACKS),
  (
    map { ($_ => \&_flag) }
      qw(attach_stacktrace auto_session_tracking background_sender
      capture_failed_requests debug default_integrations enable_backpressure_handling
      enable_db_query_source enable_http_request_source
      group_by_context_line
      include_local_variables
      include_source_context propagate_traceparent record_sql_params
      send_client_reports send_default_pii send_in_tests
      strict_trace_continuation
      trace_health_checks trace_options_requests trust_incoming_sampling)
  ),
  (map { ($_ => \&_string) } qw(dist project_root server_name)),
  (map { ($_ => \&_strings) } qw(context_tags in_app_include in_app_exclude)),
  (map { ($_ => \&_string) } qw(http_proxy https_proxy)),
  batch_flush_interval          => \&_batch_flush_interval,
  ca_certs                      => \&_readable_file,
  release                       => \&_release,
  environment                   => \&_environment,
  http_timeout                  => \&_positive_number,
  denylist                      => \&_patterns,
  disabled_integrations         => \&_integration_classes,
  dsn                           => \&_dsn,
  enable_logs                   => \&_logging_integrations,
  functions_to_trace            => \&_functions,
  event_scrubber                => \&_event_scrubber,
  failed_request_status_codes   => \&_status_codes,
  failed_request_targets        => \&_patterns,
  ignore_errors                 => \&_patterns,
  ignore_spans                  => \&_span_patterns,
  integrations                  => \&_integrations,
  max_attachment_size           => \&_positive_integer,
  max_breadcrumbs               => \&_count,
  max_request_body_size         => \&_body_size,
  max_value_length              => \&_count,
  normalize_depth               => \&_count,
  normalize_max_breadth         => \&_count,
  org_id                        => \&_org_id,
  pii_denylist                  => \&_patterns,
  sample_rate                   => \&_rate,
  shutdown_timeout              => \&_non_negative_number,
  source_context_exclude        => \&_patterns,
  template_span_min_duration_ms => \&_non_negative_number,
  trace_ignore_status_codes     => \&_status_codes,
  trace_propagation_targets     => \&_patterns,
  traces_sample_rate            => \&_rate,
  transport                     => \&_transport,
  transport_compression_level   => \&_compression_level,
  transport_queue_size          => \&_positive_integer,
  _metadata                     => \&_hash,

  # Spec: telemetry/traces/#dbquerysourcethresholdms
  db_query_source_threshold_ms => \&_non_negative_number,

 # https://develop.sentry.dev/sdk/telemetry/traces/#httprequestsourcethresholdms
  http_request_source_threshold_ms => \&_non_negative_number,
);

use constant _BODY_SIZES => qw(none small medium always);

use constant _DEFAULT_BATCH_FLUSH_INTERVAL   => 5;
use constant _DEFAULT_COMPRESSION_LEVEL      => 6;
use constant _DEFAULT_DB_QUERY_SOURCE_MS     => 100;
use constant _DEFAULT_HTTP_REQUEST_SOURCE_MS => 100;
use constant _DEFAULT_MAX_ATTACHMENT_SIZE    => 20 * 1024 * 1024;
use constant _DEFAULT_HTTP_TIMEOUT           => 2;
use constant _DEFAULT_MAX_BREADCRUMBS        => 100;
use constant _DEFAULT_MAX_VALUE_LENGTH       => 8192;
use constant _DEFAULT_NORMALIZE_DEPTH        => 10;
use constant _DEFAULT_NORMALIZE_MAX_BREADTH  => 1000;
use constant _DEFAULT_SHUTDOWN_TIMEOUT       => 2;
use constant _DEFAULT_TEMPLATE_SPAN_MIN_MS   => 1;
use constant _DEFAULT_TRANSPORT_QUEUE_SIZE   => 100;

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors
use constant _DEFAULT_FAILED_REQUEST_STATUS_CODES => [[500, 599]];

my %DEFAULTS = (
  attach_stacktrace             => sub {0},
  auto_session_tracking         => sub {1},
  capture_failed_requests       => sub {1},
  batch_flush_interval          => \&_DEFAULT_BATCH_FLUSH_INTERVAL,
  context_tags                  => sub { [] },
  default_integrations          => sub {1},
  enable_db_query_source        => sub {1},
  enable_http_request_source    => sub {1},
  environment                   => sub {'production'},
  group_by_context_line         => sub {1},
  http_timeout                  => \&_DEFAULT_HTTP_TIMEOUT,
  include_local_variables       => sub {1},
  include_source_context        => sub {1},
  enable_logs                   => sub { [] },
  failed_request_status_codes   => \&_DEFAULT_FAILED_REQUEST_STATUS_CODES,
  max_attachment_size           => \&_DEFAULT_MAX_ATTACHMENT_SIZE,
  ignore_errors                 => sub { [] },
  ignore_spans                  => sub { [] },
  max_breadcrumbs               => \&_DEFAULT_MAX_BREADCRUMBS,
  max_value_length              => \&_DEFAULT_MAX_VALUE_LENGTH,
  normalize_depth               => \&_DEFAULT_NORMALIZE_DEPTH,
  normalize_max_breadth         => \&_DEFAULT_NORMALIZE_MAX_BREADTH,
  project_root                  => sub { Cwd::getcwd() },
  propagate_traceparent         => sub {0},
  sample_rate                   => sub {1},
  send_client_reports           => sub {1},
  shutdown_timeout              => \&_DEFAULT_SHUTDOWN_TIMEOUT,
  server_name                   => \&_hostname,
  template_span_min_duration_ms => \&_DEFAULT_TEMPLATE_SPAN_MIN_MS,
  trace_health_checks           => sub {0},
  trace_ignore_status_codes     => sub { [] },
  trace_options_requests        => sub {0},
  transport_compression_level   => \&_DEFAULT_COMPRESSION_LEVEL,
  transport_queue_size          => \&_DEFAULT_TRANSPORT_QUEUE_SIZE,
  trust_incoming_sampling       => sub {1},

  # Spec: telemetry/traces/#dbquerysourcethresholdms,
  # telemetry/traces/backpressure/#configuration
  db_query_source_threshold_ms => \&_DEFAULT_DB_QUERY_SOURCE_MS,
  enable_backpressure_handling => sub {1},

  # https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource:
  # the same threshold as for database queries
  http_request_source_threshold_ms => \&_DEFAULT_HTTP_REQUEST_SOURCE_MS,
);

# The validated options with defaults, every known option present (undef
# if unset). Read-only through and through: they are shared by all code of
# the client, which builds what it derives from them once, and a
# misspelled name in the SDK dies instead of reading undef.
sub new ($class, $given = {}) {
  my (%options, @invalid);
  for my $name (sort keys %VALIDATORS) {
    my ($value, $error) = _validated($name, $given->{$name}, $given);
    push @invalid, join '', "Invalid option $name, ",
      described($given->{$name}), ": $error"
      if defined $error;
    $options{$name} = _frozen($value // scalar _default($name));
  }
  Carp::croak(join "\n", @invalid) if @invalid;
  _report_unknown($given, $options{debug});

  my $self = bless \%options, ref $class || $class;
  lock_hashref($self);
  return $self;
}

# Read accessors of the options, e.g. $options->traces_sample_rate for
# traces_sampler or hooks: a misspelled name dies where it is called. Made
# from the validators, so there is one for each option and no other.
for my $name (grep { !/\A_/ } keys %VALIDATORS) {
  die "The option $name would replace a method of Sentry::Options\n"
    if __PACKAGE__->can($name);
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  *{$name}
    = set_subname(__PACKAGE__ . "::$name", sub ($self) { $self->{$name} });
}

# A read-only copy of the lists and hashes in $value, so that the caller's
# stay theirs. Objects, code and regexes are the application's: left as
# they are. Internals::SvREADONLY is what constant.pm uses for lists, too.
sub _frozen ($value) {
  my $type = blessed $value ? '' : ref $value;
  if ($type eq 'HASH') {
    my %copy = map { ($_ => _frozen($value->{$_})) } keys $value->%*;
    return lock_hashref(\%copy);
  }
  if ($type eq 'ARRAY') {
    my @copy = map { _frozen($_) } $value->@*;
    Internals::SvREADONLY($_,    1) for @copy;
    Internals::SvREADONLY(@copy, 1);
    return \@copy;
  }
  return $value;
}

sub _default ($name) {
  my $default = $DEFAULTS{$name};
  return $default && $default->();
}

sub callback_names ($package) {
  return _CALLBACKS;
}

# A library loaded in production must not die: a misspelled option is
# reported once per process. While debugging, dying is what gets it fixed.
{
  my %warned;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    'Sentry::Options: unknown options warned about',
    sub { %warned = () }
  );

  sub _report_unknown ($given, $debug) {
    my @unknown = sort grep { !exists $VALIDATORS{$_} } keys $given->%*;
    Carp::croak("Unknown option @{[ join q{, }, @unknown ]}")
      if $debug && @unknown;
    logger->warn("Ignoring unknown option $_")
      for grep { !$warned{$_}++ } @unknown;
    return;
  }
}

# The normalized value (undef if unset), and the reason if it is invalid
# $given: all options given, for validators that check a value against
# others (_WITH_OPTIONS)
sub _validated ($name, $value, $given = {}) {
  return undef if !defined $value;
  return try_catch(
    sub {
      scalar $VALIDATORS{$name}
        ->($value, _WITH_OPTIONS->{$name} ? $given : ());
    },
    sub ($error) { (undef, $error =~ s/\n\z//r) }
  );
}

# Options the SDK reads from SENTRY_* environment variables if not given:
# those of the spec (debug is read by Sentry::Internal::Logger) and what a
# deployment sets per host or build. Invalid values die in for_init.
# Spec: foundations/client/configuration/#environment-variables
use constant _ENV_OPTIONS => qw(dist dsn enable_logs environment
  max_breadcrumbs release sample_rate send_default_pii send_in_tests
  server_name traces_sample_rate);

my %ENV_PARSERS = (
  enable_logs      => \&_env_logging_integrations,
  send_default_pii => \&_env_flag,
  send_in_tests    => \&_env_flag,
);

# A copy of the options with values from the environment for missing ones.
# Invalid values are left out quietly: this also runs where nothing is
# initialized (comparing options, before init); init reports them.
sub with_env ($package, $options) {
  my %options = $options->%*;
  for my $name (_ENV_OPTIONS) {
    next if defined $options{$name};
    my $value = Sentry::Env::get('SENTRY_' . uc $name) // next;
    my $parse = $ENV_PARSERS{$name};
    $options{$name}
      = $parse
      ? try_catch(sub { $parse->($value, $options) }, sub ($) {undef})
      : $value;
  }
  return \%options;
}

# The options of an init: those given, those from the environment, and the
# release the deployment tells of (see Sentry::Internal::Release), in a
# project_root given only: the working directory may be any checkout. Not
# in tests, whose events would differ between a checkout and CI.
# The spec says nothing of invalid values of environment variables
# (https://develop.sentry.dev/sdk/foundations/client/configuration/#environment-variables):
# they die like invalid options, unless an option given takes precedence.
sub for_init ($package, $given) {
  my @invalid;
  for my $name (_ENV_OPTIONS) {
    next if defined $given->{$name};
    my $variable = 'SENTRY_' . uc $name;
    my $value    = Sentry::Env::get($variable) // next;
    my $parse    = $ENV_PARSERS{$name}         // sub ($value, $) {$value};
    my (undef, $error)
      = try_catch(sub { _validated($name, $parse->($value, $given), $given) },
        sub ($error) { (undef, $error =~ s/\n\z//r) });
    push @invalid, "Invalid $variable '$value': $error" if defined $error;
  }
  Carp::croak(join "\n", @invalid) if @invalid;
  my $options = $package->with_env($given);
  $options->{release}
    //= Sentry::Internal::Release->detect($given->{project_root})
    if !$package->is_test_run($options);
  return $options;
}

# Words other than the flag words are no flag: whether personal data or
# logs are sent must not hinge on a typo
sub _env_flag ($value, $) {
  return Sentry::Env::flag($value)
    // die "not a flag (${\ Sentry::Env::FLAG_WORDS })\n";
}

# Names separated by commas or spaces, or a flag word to turn logs off
sub _env_logging_integrations ($value, $given) {
  return _logging_integrations(Sentry::Env::flag($value)
      // [grep {length} split /[\s,]+/, $value], $given);
}

# Spec: telemetry/traces/#sdk-configuration
sub is_tracing_enabled ($package, $options) {
  return defined $options->{traces_sample_rate}
    || defined $options->{traces_sampler};
}

# Under a test harness (prove and yath set HARNESS_ACTIVE) the SDK does not
# act as deployed, unless the application asks for it with send_in_tests
sub is_test_run ($package, $options) {
  return
    defined Sentry::Env::get('HARNESS_ACTIVE')
    && !Sentry::Env::flag($options->{send_in_tests});
}

# For code that runs without an initialized client
sub default ($package, $name) {
  my $default = $DEFAULTS{$name} or die "No default for option $name";
  return $default->();
}

# The DSN option as Sentry::DSN, undef without one. Kept beside the
# options, which are the application's to read as given.
fieldhash my %Parsed_dsn;

sub parsed_dsn ($self) {
  my $dsn = $self->{dsn} or return undef;
  return $Parsed_dsn{$self} //= Sentry::DSN->parse($dsn)->value;
}

# The sdk metadata of events and envelopes, set by Sentry::SDK->init
sub sdk_metadata ($self) {
  my $metadata = $self->{_metadata};
  return $metadata && exists $metadata->{sdk} ? $metadata->{sdk} : undef;
}

# hostname() dies if it finds no name, which must not break init
sub _hostname () {
  return eval { Sys::Hostname::hostname() };
}

sub _code ($value) {
  die "not a code reference\n" unless ref $value eq 'CODE';
  return $value;
}

# Also JSON booleans from configuration files and flag words, as in the
# environment
sub _flag ($value) {
  return Sentry::Env::flag($value)
    // die "not a boolean or flag (${\ Sentry::Env::FLAG_WORDS })\n";
}

# The logging integrations whose messages become Sentry logs (see
# Sentry::Integration::Logging), by their name in Sentry::Integration::.
# The spec wants an opt-in per integration: true for all would also turn
# on logging integrations added later.
# Spec: telemetry/logs/#auto-emitted-logs
use constant LOGGING_INTEGRATIONS => qw(Log4perl MojoLog);

# An application's own logging integrations are named by their class, and
# must be in the option integrations
sub _logging_integrations ($value, $given = {}) {
  my @names = (LOGGING_INTEGRATIONS, _own_logging_integrations($given));
  my $valid = "a list of logging integrations (@{[ join ', ', @names ]})";
  my %known = map { ($_ => 1) } @names;
  if (ref $value ne 'ARRAY') {
    my $flag = Sentry::Env::flag($value);
    return []                  if defined $flag && !$flag;
    die "$valid, not a flag\n" if $flag;
    die "$valid, not a string: use ['$value']\n"
      if !ref $value && $known{$value};
    die "$valid\n";
  }
  my @unknown = grep { !defined || ref || !$known{$_} } $value->@*;
  die "$valid; unknown: "
    . join(', ', map { defined && !ref ? "'$_'" : $_ // 'undef' } @unknown)
    . "\n"
    if @unknown;
  return [uniq sort $value->@*];
}

sub _own_logging_integrations ($given) {
  my $integrations = $given->{integrations};
  return if ref $integrations ne 'ARRAY';
  return uniq sort grep { !/\ASentry::Integration::\w+\z/ }
    map  { ref $_ }
    grep { blessed $_ && $_->isa('Sentry::Integration::Logging') }
    $integrations->@*;
}

sub _rate ($value) {
  die "not a number between 0 and 1\n" if !is_fraction($value);
  return 0+ $value;
}

sub _positive_number ($value) {
  die "not a positive number\n" if !(is_finite_number($value) && $value > 0);
  return 0+ $value;
}

# https://develop.sentry.dev/sdk/foundations/processing/batch-processor/:
# longer than 30 seconds troubles the backend's span buffer
use constant _MAX_BATCH_FLUSH_INTERVAL => 30;

sub _batch_flush_interval ($value) {
  die 'not a number of seconds above 0, at most '
    . _MAX_BATCH_FLUSH_INTERVAL . "\n"
    if !(is_finite_number($value)
      && $value > 0
      && $value <= _MAX_BATCH_FLUSH_INTERVAL);
  return 0+ $value;
}

# gzip's levels; 0 means no compression
sub _compression_level ($value) {
  die "not an integer from 0 to 9\n" if ref $value || $value !~ /\A[0-9]\z/;
  return 0+ $value;
}

sub _non_negative_number ($value) {
  die "not a non-negative number\n"
    if !(is_finite_number($value) && $value >= 0);
  return 0+ $value;
}

sub _positive_integer ($value) {
  die "not a positive integer\n" if ref $value || $value !~ /\A[1-9][0-9]*\z/;
  return 0+ $value;
}

sub _count ($value) {
  die "not a non-negative integer\n" unless $value =~ /\A[0-9]+\z/;
  return 0+ $value;
}

sub _string ($value) {
  die "not a string\n" if ref $value;
  return $value;
}

# Empty: none, and none detected either (see for_init)
sub _release ($value) {
  my $release = _string($value);
  return undef if !length $release;
  return parse_release($release)->value_or(
    sub ($reason, $) {
      die "not a release Sentry takes: $reason\n";
    }
  );
}

sub _environment ($value) {
  return parse_environment(_string($value))->value_or(
    sub ($reason, $) {
      die "not an environment Sentry takes: $reason\n";
    }
  );
}

# Copied as a whole by new, which a cycle would never end
sub _hash ($value) {
  die "not a hash reference\n" if ref $value ne 'HASH';
  die "contains itself\n"      if _has_cycle($value, {});
  return $value;
}

sub _has_cycle ($value, $ancestors) {
  my $type = blessed $value ? '' : ref $value;
  return !!0 if $type ne 'HASH' && $type ne 'ARRAY';
  return !!1 if $ancestors->{ refaddr $value };
  my %path = ($ancestors->%*, refaddr $value => 1);
  return !!any { _has_cycle($_, \%path) }
    $type eq 'HASH' ? values $value->%* : $value->@*;
}

sub _org_id ($value) {
  die "not a number\n" if ref $value || $value !~ /\A[0-9]+\z/;
  return "$value";
}

sub _readable_file ($value) {
  die "not a readable file\n" if ref $value || !-f $value || !-r _;
  return $value;
}

# A single string or a list of them
sub _strings ($value) {
  my $strings = ref $value eq 'ARRAY' ? $value : [$value];
  die "not a string or a list of strings\n"
    if any { !defined || ref } $strings->@*;
  return [$strings->@*];
}

# Kept as the normalized plain list: the options are the application's to
# read
sub _status_codes ($value) {
  return Sentry::Internal::StatusCodes->parse($value)->codes;
}

# An empty DSN turns the SDK off on purpose
sub _dsn ($value) {
  return undef if !ref $value && $value eq '';
  Sentry::DSN->parse(_string($value))->value_or(
    sub ($reason, $) {
      die "not a DSN (https://<key>\@<host>/<project id>): $reason\n";
    }
  );
  return $value;
}

# An object scrubbing events, or false for none
sub _event_scrubber ($value) {
  return 0 if !$value;
  die "not an object with an event method\n"
    if !blessed $value || !$value->can('event');
  return $value;
}

sub _body_size ($value) {
  die 'not one of ' . join(', ', _BODY_SIZES) . "\n"
    if ref $value || !any { $_ eq $value } _BODY_SIZES;
  return $value;
}

sub _integrations ($value) {
  die "not a list of integration objects\n"
    if ref $value ne 'ARRAY'
    || any { !blessed $_ || !$_->can('setup_once') } $value->@*;
  return [$value->@*];
}

use constant _FUNCTION_KEYS => qw(qualified_name op description);

# [{ qualified_name => 'Pkg::sub' }], with an op and description of the
# span, too
sub _functions ($value) {
  die "not a list of hashes\n"
    if ref $value ne 'ARRAY' || any { ref $_ ne 'HASH' } $value->@*;

  my @functions;
  for my $function ($value->@*) {
    my %spec = $function->%*;
    my $name = delete $spec{qualified_name};
    die "qualified_name is no Package::function name\n"
      if ref $name || ($name // '') !~ /\A[[:alpha:]_]\w*(?:::\w+)*::\w+\z/;
    delete @spec{ _FUNCTION_KEYS() };
    die "unknown keys @{[ sort keys %spec ]} for $name\n" if %spec;
    push @functions,
      { map { ($_ => defined $function->{$_} ? "$function->{$_}" : undef) }
        _FUNCTION_KEYS };
  }
  return \@functions;
}

# Class names or instances, as class names
sub _integration_classes ($value) {
  die "not a list of integration classes or objects\n"
    if ref $value ne 'ARRAY'
    || any { ref $_ ? !blessed $_ : !_is_class_name($_) } $value->@*;
  return [map { blessed $_ // $_ } $value->@*];
}

# A class name or an instance. One that cannot send would lose every
# event, the first one being the first sign.
sub _transport ($value) {
  my $class = blessed $value // _loaded_class($value);
  die "not a Sentry::Transport\n" unless $class->isa('Sentry::Transport');
  die "does not implement send_envelope\n"
    if $class->can('send_envelope') == Sentry::Transport->can('send_envelope');
  return $value;
}

sub _is_class_name ($name) {
  return !ref $name && $name =~ /\A[[:alpha:]_]\w*(?:::\w+)*\z/;
}

sub _loaded_class ($name) {
  die "not a class name\n" if !_is_class_name($name);
  require(($name =~ s{::}{/}gr) . '.pm') unless $name->can('new');
  return $name;
}

# A single string or regex, or a list of them
sub _patterns ($value) {
  my $patterns = ref $value eq 'ARRAY' ? $value : [$value];
  for my $pattern ($patterns->@*) {
    die "not a string or regex\n"
      if !defined $pattern || (ref $pattern && ref $pattern ne 'Regexp');
  }
  return [$patterns->@*];
}

sub _span_patterns ($value) {
  return Sentry::Internal::Tracing::IgnoreSpans->parse($value)->patterns;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Options - The validated options of a client

=head1 SYNOPSIS

  my $options = Sentry::SDK->get_client->get_options;
  my $release = $options->release;

=head1 DESCRIPTION

The options of L<Sentry::SDK/"init"> as the client uses them: validated,
with defaults filled in and C<SENTRY_*> environment variables applied. The
options are documented in L<Sentry::SDK/"init">.

Each option has a read accessor of its name; a misspelled name dies as an
unknown method:

  my $rate = Sentry::SDK->get_client->get_options->traces_sample_rate;

The object is also a hash reference holding every option, C<undef> if
unset. It is immutable, the lists and hashes in it included (copies of
those given): changing a value dies, and so does reading an option that
does not exist, so a misspelled name is noticed instead of reading as
unset. A client keeps
its options for its lifetime; L<Sentry::SDK/"init"> creates a new client
for others.

=head1 INTERNAL METHODS

Used by the SDK; not part of the public API, may change without notice.

=head2 new

  my $options = Sentry::Options->new(\%options);

Validates the options and dies on invalid values, with one line per
option naming the option, the value and what it takes, e.g.
C<Invalid option max_request_body_size, 'never': not one of none, small,
medium, always>. An unknown option is dropped with a warning (once per
process and name), or dies with the option C<debug>.

=head2 for_init

  my $options = Sentry::Options->for_init(\%given);

The options given to L<Sentry::SDK/"init"> with the C<SENTRY_*>
environment variables applied for those not given; dies on invalid values
of the variables it applies, e.g. C<Invalid SENTRY_TRACES_SAMPLE_RATE
'often': not a number between 0 and 1>.

=head2 parsed_dsn

The C<dsn> option as L<Sentry::DSN>, C<undef> without one. The option
itself stays the string the application gave.

=head2 sdk_metadata

The C<sdk> of events and envelopes (name, version, packages), C<undef> if
not set.

=head2 is_test_run

  my $is_test_run = Sentry::Options->is_test_run(\%options);

Whether the process runs under a test harness (C<HARNESS_ACTIVE>) and the
options do not ask to send all the same (L<Sentry::SDK/"send_in_tests">).

=head2 callback_names, default, with_env

The names of the callback options, the default of an option, and the
options with the C<SENTRY_*> environment variables applied, invalid ones
left out quietly (L</for_init> refuses them).

=cut
