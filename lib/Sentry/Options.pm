package Sentry::Options;
use Sentry::Base;

use Cwd            ();
use List::Util     qw(any);
use Scalar::Util   qw(blessed looks_like_number);
use Sentry::DSN    ();
use Sentry::Logger qw(logger);
use Sys::Hostname  ();
use Sentry::Try    qw(try_catch);

# Options are validated once at init: the code reading them runs inside
# instrumented calls of the application and must not die on bad values.
# A validator returns the normalized value or dies with the reason.
use constant _CALLBACKS =>
  qw(before_breadcrumb before_send before_send_transaction);

my %VALIDATORS = (
  (map { ($_ => \&_code) } _CALLBACKS),
  (
    map { ($_ => \&_flag) }
      qw(attach_stacktrace debug default_integrations include_source_context
      record_sql_params send_client_reports send_default_pii
      strict_trace_continuation)
  ),
  (
    map { ($_ => \&_string) }
      qw(dist environment project_root release server_name)
  ),
  (map { ($_ => \&_strings) } qw(in_app_include in_app_exclude)),
  (map { ($_ => \&_string) } qw(http_proxy https_proxy)),
  ca_certs                    => \&_readable_file,
  http_timeout                => \&_positive_number,
  denylist                    => \&_patterns,
  dsn                         => \&_dsn,
  ignore_errors               => \&_patterns,
  ignore_transactions         => \&_transaction_patterns,
  integrations                => \&_integrations,
  max_breadcrumbs             => \&_count,
  max_request_body_size       => \&_body_size,
  max_spans                   => \&_count,
  max_value_length            => \&_count,
  normalize_depth             => \&_count,
  normalize_max_breadth       => \&_count,
  org_id                      => \&_org_id,
  sample_rate                 => \&_rate,
  shutdown_timeout            => \&_non_negative_number,
  trace_propagation_targets   => \&_patterns,
  traces_sample_rate          => \&_rate,
  transport                   => \&_transport,
  transport_compression_level => \&_compression_level,
  transport_queue_size        => \&_positive_integer,
);

use constant _BODY_SIZES => qw(never small medium always);

use constant _DEFAULT_COMPRESSION_LEVEL     => 6;
use constant _DEFAULT_HTTP_TIMEOUT          => 2;
use constant _DEFAULT_MAX_BREADCRUMBS       => 100;
use constant _DEFAULT_MAX_SPANS             => 1000;
use constant _DEFAULT_MAX_VALUE_LENGTH      => 8192;
use constant _DEFAULT_NORMALIZE_DEPTH       => 10;
use constant _DEFAULT_NORMALIZE_MAX_BREADTH => 1000;
use constant _DEFAULT_SHUTDOWN_TIMEOUT      => 2;
use constant _DEFAULT_TRANSPORT_QUEUE_SIZE  => 100;

my %DEFAULTS = (
  attach_stacktrace           => sub {0},
  http_timeout                => \&_DEFAULT_HTTP_TIMEOUT,
  include_source_context      => sub {1},
  ignore_errors               => sub { [] },
  ignore_transactions         => sub { [] },
  max_breadcrumbs             => \&_DEFAULT_MAX_BREADCRUMBS,
  max_spans                   => \&_DEFAULT_MAX_SPANS,
  max_value_length            => \&_DEFAULT_MAX_VALUE_LENGTH,
  normalize_depth             => \&_DEFAULT_NORMALIZE_DEPTH,
  normalize_max_breadth       => \&_DEFAULT_NORMALIZE_MAX_BREADTH,
  project_root                => sub { Cwd::getcwd() },
  sample_rate                 => sub {1},
  send_client_reports         => sub {1},
  shutdown_timeout            => \&_DEFAULT_SHUTDOWN_TIMEOUT,
  server_name                 => \&_hostname,
  transport_compression_level => \&_DEFAULT_COMPRESSION_LEVEL,
  transport_queue_size        => \&_DEFAULT_TRANSPORT_QUEUE_SIZE,
);

# Returns a normalized copy; options it doesn't know are passed through
sub normalize ($package, $options) {
  my %normalized = $options->%*;

  for my $name (sort keys %VALIDATORS) {
    my $value = _validated($name, delete $normalized{$name});
    if (defined $value) {
      $normalized{$name} = $value;
    } elsif (my $default = $DEFAULTS{$name}) {
      $normalized{$name} = $default->();
    }
  }

  return \%normalized;
}

# The normalized callback options (before_send etc.), undef where missing
sub callbacks ($package, $options) {
  return { map { ($_ => _validated($_, $options->{$_})) } _CALLBACKS };
}

sub _validated ($name, $value) {
  return undef unless defined $value;

  return try_catch(
    sub { $VALIDATORS{$name}->($value) },
    sub ($error) {
      chomp $error;
      logger->warn("Ignoring invalid option $name: $error");
      return undef;
    }
  );
}

# Options the SDK reads from SENTRY_* environment variables if not given
use constant _ENV_OPTIONS =>
  qw(dsn environment max_breadcrumbs release traces_sample_rate);

# A copy of the options with values from the environment for missing ones
sub with_env ($package, $options) {
  my %options = $options->%*;
  $options{$_} //= _from_env('SENTRY_' . uc $_) for _ENV_OPTIONS;
  return \%options;
}

# Deployments often define variables they don't use as empty strings; that
# must not trigger warnings about invalid options
sub _from_env ($name) {
  my $value = $ENV{$name};
  return defined $value && length $value ? $value : undef;
}

# For code that runs without an initialized client
sub default ($package, $name) {
  my $default = $DEFAULTS{$name} or die "No default for option $name";
  return $default->();
}

# hostname() dies if it finds no name, which must not break init
sub _hostname () {
  return eval { Sys::Hostname::hostname() };
}

sub _code ($value) {
  die "not a code reference\n" unless ref $value eq 'CODE';
  return $value;
}

sub _flag ($value) {
  die "not a boolean\n" if ref $value && !_is_boolean($value);
  return $value ? 1 : 0;
}

# JSON booleans from configuration files
sub _is_boolean ($value) {
  return blessed $value && $value->isa('JSON::PP::Boolean');
}

sub _rate ($value) {
  die "not a number between 0 and 1\n"
    if !(looks_like_number($value) && $value >= 0 && $value <= 1);    # NaN
  return 0+ $value;
}

# NaN and infinity look like numbers, too; only finite ones equal
# themselves after subtracting themselves
sub _positive_number ($value) {
  die "not a positive number\n"
    if ref $value
    || !looks_like_number($value)
    || !($value > 0 && $value - $value == 0);
  return 0+ $value;
}

# gzip's levels; 0 means no compression
sub _compression_level ($value) {
  die "not an integer from 0 to 9\n" if ref $value || $value !~ /\A[0-9]\z/;
  return 0+ $value;
}

sub _non_negative_number ($value) {
  die "not a non-negative number\n"
    if ref $value
    || !looks_like_number($value)
    || !($value >= 0 && $value - $value == 0);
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

sub _dsn ($value) {
  my $dsn = Sentry::DSN->parse(_string($value));
  die "not a DSN (https://<key>\@<host>/<project id>)\n"
    if !$dsn
    || ($dsn->protocol // '') !~ /\Ahttps?\z/
    || !$dsn->host
    || !$dsn->user
    || !defined $dsn->project_id;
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

# A class name or an instance
sub _transport ($value) {
  my $class = blessed $value // _loaded_class($value);
  die "not a Sentry::Transport\n" unless $class->isa('Sentry::Transport');
  return $value;
}

sub _loaded_class ($name) {
  die "not a class name\n"
    if ref $name || $name !~ /\A[[:alpha:]_]\w*(?:::\w+)*\z/;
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

# Like sentry-python: strings are regexes matching the end of the name
sub _transaction_patterns ($value) {
  return [map { _suffix_regex($_) } _patterns($value)->@*];
}

sub _suffix_regex ($pattern) {
  return $pattern if ref $pattern;
  return eval {qr/$pattern\z/} // die "invalid regex '$pattern'\n";
}

1;
