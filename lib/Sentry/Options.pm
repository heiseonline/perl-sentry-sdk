package Sentry::Options;
use Mojo::Base -strict, -signatures;

use Scalar::Util   qw(looks_like_number);
use Sentry::Logger qw(logger);
use Sys::Hostname  ();
use Try::Tiny      qw(catch try);

# Options are validated once at init: the code reading them runs inside
# instrumented calls of the application and must not die on bad values.
# A validator returns the normalized value or dies with the reason.
my %VALIDATORS = (
  before_breadcrumb         => \&_code,
  before_send               => \&_code,
  before_send_transaction   => \&_code,
  ignore_errors             => \&_patterns,
  ignore_transactions       => \&_transaction_patterns,
  max_breadcrumbs           => \&_count,
  max_spans                 => \&_count,
  max_value_length          => \&_count,
  normalize_depth           => \&_count,
  normalize_max_breadth     => \&_count,
  sample_rate               => \&_rate,
  server_name               => \&_string,
  trace_propagation_targets => \&_patterns,
  traces_sample_rate        => \&_rate,
);

my %DEFAULTS = (
  ignore_errors         => sub { [] },
  ignore_transactions   => sub { [] },
  max_breadcrumbs       => sub {100},
  max_spans             => sub {1000},
  max_value_length      => sub {250},
  normalize_depth       => sub {10},
  normalize_max_breadth => sub {1000},
  sample_rate           => sub {1},
  server_name           => \&_hostname,
);

# Returns a normalized copy; options it doesn't know are passed through
sub normalize ($package, $options) {
  my %normalized = $options->%*;

  for my $name (sort keys %VALIDATORS) {
    my $value = $normalized{$name};
    delete $normalized{$name};

    if (defined $value) {
      try {
        $normalized{$name} = $VALIDATORS{$name}->($value);
      } catch {
        chomp(my $reason = $_);
        logger->warn("Ignoring invalid option $name: $reason");
      };
    }

    $normalized{$name} //= $DEFAULTS{$name}->() if $DEFAULTS{$name};
  }

  return \%normalized;
}

# hostname() dies if it finds no name, which must not break init
sub _hostname () {
  return eval { Sys::Hostname::hostname() };
}

sub _code ($value) {
  die "not a code reference\n" unless ref $value eq 'CODE';
  return $value;
}

sub _rate ($value) {
  die "not a number between 0 and 1\n"
    unless looks_like_number($value) && $value >= 0 && $value <= 1;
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
  return [
    map {
      my $pattern = $_;
      ref $pattern ? $pattern : eval {qr/$pattern\z/}
        // die "invalid regex '$pattern'\n";
    } _patterns($value)->@*
  ];
}

1;
