use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Basename qw(basename);

# Each integration owns its origins; together they must stay telling apart.
# Spec: telemetry/traces/trace-origin/ (type.category.name, lower case)

my $lib = "$FindBin::RealBin/../lib";

# The integrations and the adapters of the frameworks they don't patch,
# those whose framework is installed
my @classes = (
  (
    map {
      'Sentry::Integration::' . basename($_, '.pm')
    } glob "$lib/Sentry/Integration/*.pm"
  ),
  grep {
    my $file = s{::}{/}gr . '.pm';
    eval {
      require $file;
      1;
    };
  } qw(Plack::Middleware::SentrySDK Mojolicious::Plugin::SentrySDK),
);

# auto alone is the default of integrations that record nothing; manual
# that of the application's own code
my %origins_of = map {
  my $class = $_;
  require (s{::}{/}gr . '.pm');
  my @origins = $class->can('origins') ? $class->origins : $class->origin;
  @origins = grep { $_ ne 'auto' && $_ ne 'manual' } @origins;
  @origins ? ($class => \@origins) : ();
} @classes;

describe 'The origins of the integrations' => sub {
  it 'are auto.<category>.<name> in lower case' => sub {
    is_deeply
      [
        grep { !/\Aauto\.[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)?\z/ }
          map { $_->@* }
          values %origins_of,
      ],
      [];
  };

  it 'belong to one integration each' => sub {
    my %owners;
    for my $class (sort keys %origins_of) {
      push $owners{$_}->@*, $class for $origins_of{$class}->@*;
    }
    is_deeply
      { map { ($_ => $owners{$_}) } grep { $owners{$_}->@* > 1 } keys %owners },
      {};
  };

  # Also guards against finding none: each web adapter has one
  it 'include those of the web adapters' => sub {
    is_deeply
      [
        grep { !$origins_of{$_} }
          grep { /::(?:CGI|CGIApplication|FCGI|ModPerl|SentrySDK)\z/ }
          @classes,
      ],
      [];
  };
};

runtests;
