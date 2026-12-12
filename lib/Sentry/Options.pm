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
use Sentry::Internal::Option               ();
use Sentry::Internal::Type                 qw(
  CODE
  FLAG
  NON_NEGATIVE_INTEGER
  NON_NEGATIVE_NUMBER
  one_of
  POSITIVE_INTEGER
  POSITIVE_NUMBER
  RATE
  STRING
);
use Sentry::Internal::Value qw(described is_finite_number);
use Sub::Util               qw(set_subname);

# Unknown options die (with debug) where init was called
our @CARP_NOT = qw(Sentry::SDK Sentry::Client);

# Options are validated once at init, which dies on invalid values: a
# misconfigured SDK must not run on as if configured, and the code reading
# options runs inside instrumented calls of the application, where it must
# not die.

# Each option once, with all the SDK knows of it: how it is validated (see
# Sentry::Internal::Type), its default, whether SENTRY_<NAME> sets it
# (true, or code parsing the variable's words), whether the transport takes
# it, and where the reference in Sentry::SDK documents it (topic, and doc
# for a heading shared with others). The README and the reference are
# checked against it (xt/author/options-documented.t).
my @OPTIONS;
my %OPTION;

use constant _MAX_ATTACHMENT_SIZE => 20 * 1024 * 1024;

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors
use constant _SERVER_ERRORS => (500, 599);

sub _declare ($topic, @declarations) {
  while (my ($name, $declaration) = splice @declarations, 0, 2) {
    my $option = Sentry::Internal::Option->new(
      name => $name,
      ($topic ? (topic => $topic) : ()), $declaration->%*
    );
    die "The option $name is declared twice\n" if $OPTION{$name};
    push @OPTIONS, $option;
    $OPTION{$name} = $option;
  }
  return;
}

_declare(
  'Basics',
  dsn         => { validator => \&_dsn,     env => !!1 },
  release     => { validator => \&_release, env => !!1 },
  environment =>
    { validator => \&_environment, env => !!1, default => 'production' },
  dist        => { validator => STRING, env => !!1 },
  server_name => { validator => STRING, env => !!1, default => \&_hostname },

  # SENTRY_DEBUG is the logger's, which takes contexts, too
  debug                 => { validator => FLAG },
  auto_session_tracking => { validator => FLAG, default => !!1 },
  send_in_tests => { validator => FLAG, env => !!1, env_parser => \&_env_flag },
);

_declare(
  'Errors',
  sample_rate       => { validator => RATE,        env => !!1, default => 1 },
  before_send       => { validator => CODE,        callback => !!1 },
  ignore_errors     => { validator => \&_patterns, default  => sub { [] } },
  attach_stacktrace => { validator => FLAG,        default  => !!0 },
  include_source_context  => { validator => FLAG, default => !!1 },
  source_context_exclude  => { validator => \&_patterns },
  group_by_context_line   => { validator => FLAG, default => !!1 },
  include_local_variables => { validator => FLAG, default => !!1 },
  project_root   => { validator => STRING, default => sub { Cwd::getcwd() } },
  in_app_include =>
    { validator => \&_strings, doc => 'in_app_include, in_app_exclude' },
  in_app_exclude =>
    { validator => \&_strings, doc => 'in_app_include, in_app_exclude' },
  before_breadcrumb => { validator => CODE, callback => !!1 },
  max_breadcrumbs   =>
    { validator => NON_NEGATIVE_INTEGER, env => !!1, default => 100 },
  max_attachment_size =>
    { validator => POSITIVE_INTEGER, default => _MAX_ATTACHMENT_SIZE },
  capture_failed_requests => { validator => FLAG, default => !!1 },

# https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors
  failed_request_status_codes => {
    validator => \&_status_codes,
    default   => sub { [[_SERVER_ERRORS]] }
  },
  failed_request_targets => { validator => \&_patterns },
);

_declare(
  'Tracing',
  traces_sample_rate => { validator => RATE, env      => !!1 },
  traces_sampler     => { validator => CODE, callback => !!1 },
  before_send_span   => { validator => CODE, callback => !!1 },
  ignore_spans => { validator => \&_span_patterns, default => sub { [] } },
  trace_health_checks       => { validator => FLAG, default => !!0 },
  trace_ignore_status_codes =>
    { validator => \&_status_codes, default => sub { [] } },
  trace_options_requests        => { validator => FLAG, default => !!0 },
  template_span_min_duration_ms =>
    { validator => NON_NEGATIVE_NUMBER, default => 1 },
  functions_to_trace => { validator => \&_functions },

  # https://develop.sentry.dev/sdk/telemetry/traces/#dbquerysourcethresholdms
  enable_db_query_source => {
    validator => FLAG,
    default   => !!1,
    doc       => 'enable_db_query_source, db_query_source_threshold_ms'
  },
  db_query_source_threshold_ms => {
    validator => NON_NEGATIVE_NUMBER,
    default   => 100,
    doc       => 'enable_db_query_source, db_query_source_threshold_ms'
  },

  # https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource:
  # the same threshold as for database queries
  enable_http_request_source => {
    validator => FLAG,
    default   => !!1,
    doc       => 'enable_http_request_source, http_request_source_threshold_ms'
  },
  http_request_source_threshold_ms => {
    validator => NON_NEGATIVE_NUMBER,
    default   => 100,
    doc       => 'enable_http_request_source, http_request_source_threshold_ms'
  },
  trace_propagation_targets => { validator => \&_patterns },
  propagate_traceparent     => { validator => FLAG, default => !!0 },
  org_id                    => { validator => \&_org_id },
  strict_trace_continuation => { validator => FLAG },
  trust_incoming_sampling   => { validator => FLAG, default => !!1 },

  # https://develop.sentry.dev/sdk/telemetry/traces/backpressure/#configuration
  enable_backpressure_handling => { validator => FLAG, default => !!1 },
);

_declare(
  'Logs and metrics',
  enable_logs => {
    validator    => \&_logging_integrations,
    with_options => !!1,
    env          => !!1,
    env_parser   => \&_env_logging_integrations,
    default      => sub { [] }
  },
  before_send_log      => { validator => CODE, callback => !!1 },
  before_send_metric   => { validator => CODE, callback => !!1 },
  batch_flush_interval =>
    { validator => \&_batch_flush_interval, default => 5, transport => !!1 },
  context_tags => { validator => \&_strings, default => sub { [] } },
);

_declare('User feedback',
  before_send_feedback => { validator => CODE, callback => !!1 });

_declare(
  'Privacy',
  send_default_pii =>
    { validator => FLAG, env => !!1, env_parser => \&_env_flag },
  denylist              => { validator => \&_patterns },
  pii_denylist          => { validator => \&_patterns },
  event_scrubber        => { validator => \&_event_scrubber },
  max_request_body_size =>
    { validator => one_of(qw(none small medium always)) },
  record_sql_params => { validator => FLAG },
);

_declare(
  'Limits of event data',
  max_value_length => { validator => NON_NEGATIVE_INTEGER, default => 8192 },
  normalize_depth  => {
    validator => NON_NEGATIVE_INTEGER,
    default   => 10,
    doc       => 'normalize_depth and normalize_max_breadth'
  },
  normalize_max_breadth => {
    validator => NON_NEGATIVE_INTEGER,
    default   => 1000,
    doc       => 'normalize_depth and normalize_max_breadth'
  },
);

_declare(
  'Integrations',
  integrations          => { validator => \&_integrations },
  default_integrations  => { validator => FLAG, default => !!1 },
  disabled_integrations => { validator => \&_integration_classes },
);

_declare(
  'Sending',
  transport         => { validator => \&_transport },
  background_sender => { validator => FLAG, transport => !!1 },
  http_timeout      =>
    { validator => POSITIVE_NUMBER, default => 2, transport => !!1 },
  shutdown_timeout =>
    { validator => NON_NEGATIVE_NUMBER, default => 2, transport => !!1 },
  transport_queue_size =>
    { validator => POSITIVE_INTEGER, default => 100, transport => !!1 },

  # gzip's levels; 0 means no compression
  transport_compression_level =>
    { validator => \&_compression_level, default => 6, transport => !!1 },
  send_client_reports =>
    { validator => FLAG, default => !!1, transport => !!1 },
  http_proxy =>
    { validator => STRING, transport => !!1, doc => 'http_proxy, https_proxy' },
  https_proxy =>
    { validator => STRING, transport => !!1, doc => 'http_proxy, https_proxy' },
  ca_certs => { validator => \&_readable_file, transport => !!1 },
);

# The SDK's own: the sdk metadata init sets
_declare(undef, _metadata => { validator => \&_hash });

# The validated options with defaults, every known option present (undef
# if unset). Read-only through and through: they are shared by all code of
# the client, which builds what it derives from them once, and a
# misspelled name in the SDK dies instead of reading undef.
sub new ($class, $given = {}) {
  my (%options, @invalid);
  for my $option (@OPTIONS) {
    my $name  = $option->name;
    my $value = $given->{$name};
    if (defined $value) {
      my $result = $option->parse($value, $given);
      push @invalid,
        "Invalid option $name, " . described($value) . ': ' . $result->detail
        if !$result->is_ok;
      $value = $result->value_or(sub (@) {undef});
    }
    $options{$name} = _frozen($value // $option->default_value);
  }
  Carp::croak(join "\n", sort @invalid) if @invalid;
  _report_unknown($given, $options{debug});

  my $self = bless \%options, ref $class || $class;
  lock_hashref($self);
  return $self;
}

# Read accessors of the options, e.g. $options->traces_sample_rate for
# traces_sampler or hooks: a misspelled name dies where it is called. One
# for each option and no other.
for my $name (map { $_->name } grep { !$_->is_internal } @OPTIONS) {
  die "The option $name would replace a method of Sentry::Options\n"
    if __PACKAGE__->can($name);
  no strict 'refs';    ## no critic (TestingAndDebugging::ProhibitNoStrict)
  *{$name}
    = set_subname(__PACKAGE__ . "::$name", sub ($self) { $self->{$name} });
}

# The declarations (Sentry::Internal::Option), in the order of the
# reference
sub declarations ($package) {
  return @OPTIONS;
}

sub declaration ($package, $name) {
  return $OPTION{$name} // Carp::croak("No option $name");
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

sub callback_names ($package) {
  return map { $_->name } grep { $_->callback } @OPTIONS;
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
    my @unknown = sort grep { !$OPTION{$_} } keys $given->%*;
    Carp::croak("Unknown option @{[ join q{, }, @unknown ]}")
      if $debug && @unknown;
    logger->warn("Ignoring unknown option $_")
      for grep { !$warned{$_}++ } @unknown;
    return;
  }
}

# The values of the SENTRY_* environment variables of options not given,
# and a message for each one that is invalid
sub _from_env ($given) {
  my (%values, @invalid);
  for my $option (grep { $_->env } @OPTIONS) {
    my $name = $option->name;
    next if defined $given->{$name};
    my $result = $option->from_env($given) // next;
    my $valid
      = $result->is_ok ? $option->parse($result->value, $given) : $result;
    push @invalid,
        'Invalid '
      . $option->variable . " '"
      . Sentry::Env::get($option->variable) . "': "
      . $valid->detail
      if !$valid->is_ok;
    $values{$name} = $result->value if $result->is_ok;
  }
  return (\%values, @invalid);
}

# A copy of the options with values from the environment for missing ones.
# Invalid values are left out quietly: this also runs where nothing is
# initialized (comparing options, before init); init reports them.
sub with_env ($package, $options) {
  my ($from_env) = _from_env($options);
  return { $options->%*, $from_env->%* };
}

# The options of an init: those given, those from the environment, and the
# release the deployment tells of (see Sentry::Internal::Release), in a
# project_root given only: the working directory may be any checkout. Not
# in tests, whose events would differ between a checkout and CI.
# The spec says nothing of invalid values of environment variables
# (https://develop.sentry.dev/sdk/foundations/client/configuration/#environment-variables):
# they die like invalid options, unless an option given takes precedence.
sub for_init ($class, $given) {
  my ($from_env, @invalid) = _from_env($given);
  Carp::croak(join "\n", sort @invalid) if @invalid;
  my %options = ($given->%*, $from_env->%*);
  $options{release}
    //= Sentry::Internal::Release->detect($given->{project_root})
    if !_is_test_run($options{send_in_tests});
  return $class->new(\%options);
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
sub is_tracing_enabled ($self) {
  return defined $self->{traces_sample_rate} || defined $self->{traces_sampler};
}

# Under a test harness (prove and yath set HARNESS_ACTIVE) the SDK does not
# act as deployed, unless the application asks for it with send_in_tests
sub is_test_run ($self) {
  return _is_test_run($self->{send_in_tests});
}

sub _is_test_run ($send_in_tests) {
  return
    defined Sentry::Env::get('HARNESS_ACTIVE')
    && !Sentry::Env::flag($send_in_tests);
}

# The default of an option, for code that runs without an initialized
# client
sub default ($package, $name) {
  my $option = $package->declaration($name);
  Carp::croak("No default for option $name") if !defined $option->default;
  return $option->default_value;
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

# The class of the transport, which creates it from the options unless
# the option is a transport already. Loaded: the HTTP transport, the
# default, takes its options' declarations from this module.
sub transport_class ($self) {
  my $transport = $self->{transport};
  return blessed $transport // $transport if defined $transport;
  require Sentry::Transport::Http;
  return 'Sentry::Transport::Http';
}

# What the transport takes of the options set: those declared with
# transport, named alike (see Sentry::Transport::Http)
sub transport_settings ($self) {
  return
    map  { ($_ => $self->{$_}) }
    grep { defined $self->{$_} }
    map  { $_->name } grep { $_->transport } @OPTIONS;
}

# hostname() dies if it finds no name, which must not break init
sub _hostname () {
  return eval { Sys::Hostname::hostname() };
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

# Empty: none, and none detected either (see for_init)
sub _release ($value) {
  my $release = STRING->($value);
  return undef if !length $release;
  return parse_release($release)->value_or(
    sub ($reason, $) {
      die "not a release Sentry takes: $reason\n";
    }
  );
}

sub _environment ($value) {
  return parse_environment(STRING->($value))->value_or(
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

# An empty DSN turns the SDK off on purpose: kept, unlike none at all
sub _dsn ($value) {
  return $value if !ref $value && $value eq '';
  Sentry::DSN->parse(STRING->($value))->value_or(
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
unset. Options that turn something on or off hold native booleans
(C<!!1>, C<!!0>), whatever form they were given in. A client keeps its
options for its lifetime; L<Sentry::SDK/"init"> creates a new client for
others.

=head1 METHODS

=head2 is_tracing_enabled

Whether L<Sentry::SDK/"traces_sample_rate"> or
L<Sentry::SDK/"traces_sampler"> is set.

=head2 is_test_run

Whether the process runs under a test harness (C<HARNESS_ACTIVE>) and the
options do not ask to send all the same (L<Sentry::SDK/"send_in_tests">).

=head2 parsed_dsn

The C<dsn> option as L<Sentry::DSN>, C<undef> without one. The option
itself stays the string the application gave, an empty one too.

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

The options of L<Sentry::SDK/"init">: those given, with the C<SENTRY_*>
environment variables applied for those not given and the release
detected (see L<Sentry::SDK/"release">). Dies on invalid values of the
variables it applies, e.g. C<Invalid SENTRY_TRACES_SAMPLE_RATE 'often':
not a number between 0 and 1>, and of the options.

=head2 declarations, declaration

  my @declarations = Sentry::Options->declarations;
  my $declaration  = Sentry::Options->declaration('sample_rate');

What the SDK knows of each option (C<Sentry::Internal::Option>): its
validator, default, environment variable, whether the transport takes it
and where the reference documents it, in the order of the reference.

=head2 sdk_metadata

The C<sdk> of events and envelopes (name, version, packages), C<undef> if
not set.

=head2 transport_class, transport_settings

The class of the transport (L<Sentry::Transport::Http> unless the option
C<transport> names another or is one), and the options it takes, as
pairs for its constructor.

=head2 callback_names, default, with_env

The names of the callback options, the default of an option, and the
options with the C<SENTRY_*> environment variables applied, invalid ones
left out quietly (L</for_init> refuses them).

=cut
