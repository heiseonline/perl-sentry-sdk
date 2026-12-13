use FindBin ();
use lib "$FindBin::RealBin/lib";
use Sentry::Internal::Base;

use File::Find ();
use Test::More;

# The layers of lib/, from the inside out:
#
#   leaves     Sentry::SDK::Version: loads nothing, for tools and the sender
#              process
#   core       everything not below: the scopes, the client and its
#              internals (Sentry::Internal::*), tracing, transports
#   integrations
#              Sentry::Integration::* and their helpers
#              (Sentry::Internal::Integration::*): they build on the core
#   entry points
#              Sentry::SDK, the facade applications call, and what
#              initializes it for them: Sentry::SDK::Auto, Sentry::Test and
#              the framework plugins
#
# A layer uses those inside it only. The core knows integrations by the
# interface they implement (Sentry::Integration::Base) and by name, loading
# them through its registry (Sentry::Internal::Integration), which is the
# one place between the two. Applications mock the functions of Sentry::SDK
# in their tests: code of the SDK calls Sentry::Scope and the internals
# instead.

my %ENTRY_POINTS = map { ($_ => 1) } qw(
  Sentry::SDK Sentry::SDK::Auto Sentry::Test CGI::Application::Plugin::Sentry
  Mojolicious::Plugin::SentrySDK Plack::Middleware::SentrySDK
);

# Core modules allowed to name an integration, and which
my %CORE_USES_INTEGRATION = (
  'Sentry::Internal::Client::Integrations' => {
    'Sentry::Integration::Base' => 'the interface of integrations',
    'Sentry::Integration::FunctionsToTrace' => 'the option functions_to_trace',
  },
);

sub is_integration($module) {
  return $module =~ /\ASentry::(?:Internal::)?Integration::/;
}

sub layer_of($module) {
  return 'leaf' if $module eq 'Sentry::SDK::Version';
  return 'entry point' if $ENTRY_POINTS{$module};
  return 'integration' if is_integration($module);
  return 'core';
}

# The modules of lib/ with the modules of lib/ each loads (use, require)
sub modules_and_uses() {
  my %uses;
  File::Find::find(
    {
      no_chdir => 1,
      wanted => sub {
        return if !/\.pm\z/;
        open my $fh, '<', $_ or die "Cannot read $_: $!\n";
        my ($package, $in_pod);
        while (my $line = <$fh>) {
          last if $line =~ /\A__END__\b/;
          if ($line =~ /\A=(\w+)/) {
            $in_pod = $1 ne 'cut';
            next;
          }
          next if $in_pod;
          $package //= $1 if $line =~ /\Apackage\s+([\w:]+)/;
          $uses{$package}{$1} = 1
            if $package && $line =~ /\A\s*(?:use|require)\s+([A-Z][\w:]*)/;
        }
      },
    },
    'lib',
  );
  my %ours = map { ($_ => 1) } keys %uses;
  return {
    map {
      my $module = $_;
      ($module => [sort grep { $ours{$_} } keys $uses{$module}->%*]);
    } keys %uses,
  };
}

my $uses = modules_and_uses();
my @modules = sort keys $uses->%*;

# What may load what, by layer: a layer inside, or the same
my %MAY_USE = (
  leaf => {},
  core => { leaf => 1, core => 1 },
  integration => { leaf => 1, core => 1, integration => 1 },
  'entry point' => {
    leaf => 1,
    core => 1,
    integration => 1,
    'entry point' => 1,
  },
);

my @crossing;
for my $module (@modules) {
  my $layer = layer_of($module);
  for my $used ($uses->{$module}->@*) {
    next if $MAY_USE{$layer}{layer_of($used)};
    next if $CORE_USES_INTEGRATION{$module}{$used};
    push @crossing, "$module ($layer) uses $used (@{[ layer_of($used) ]})";
  }
}
is_deeply \@crossing, [], 'no layer uses one further out';

# The registry is how the core reaches integrations: it belongs to the core
# and loads integrations by name only
is_deeply
  [grep { is_integration($_) } $uses->{'Sentry::Internal::Integration'}->@*],
  [],
  'the registry of integrations loads none by use';

# Sentry::SDK is the API of applications, also within the entry points it
# is the facade of: nothing else of the SDK calls it
is_deeply
  [
    grep {
      my $module = $_;
      !$ENTRY_POINTS{$module} &&
        grep { $_ eq 'Sentry::SDK' } $uses->{$module}->@*;
    } @modules,
  ],
  [],
  'only entry points use Sentry::SDK';

# Exceptions no longer needed would hide a rule nobody checks
is_deeply
  [
    map {
      my $module = $_;
      map { "$module -> $_" }
        grep {
          my $used = $_;
          !grep { $_ eq $used } ($uses->{$module} // [])->@*;
        }
        sort keys $CORE_USES_INTEGRATION{$module}->%*;
    } sort keys %CORE_USES_INTEGRATION,
  ],
  [],
  'every exception is used';

# The sender process reads the version without the SDK
sub loaded_by($module) {
  my (%seen, @queue);
  @queue = ($module);
  while (defined(my $next = shift @queue)) {
    next if $seen{$next}++;
    push @queue, ($uses->{$next} // [])->@*;
  }
  return \%seen;
}
my $sender = loaded_by('Sentry::Internal::Transport::SenderProcess::Main');
is_deeply
  [
    grep { $sender->{$_} } qw(
      Sentry::SDK Sentry::Scope Sentry::Client Sentry::Options
    ),
  ],
  [],
  'the sender process loads neither the SDK nor a client';

done_testing;
