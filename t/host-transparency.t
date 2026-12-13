use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use JSON::PP       ();
use Local::Capture qw(capture);

# Runs t/lib/Fixture/HostTransparency/host.pl with or without the SDK:
# what the application observes of itself
sub host ($with_sdk, $scenario) {
  my $status;
  my ($stdout, $stderr) = capture {
    system $^X, (map {"-I$_"} grep { !ref } @INC),
      "$FindBin::RealBin/lib/Fixture/HostTransparency/host.pl",
      $with_sdk ? 1 : 0, $scenario;
    $status = $?;
  };
  return {
    status => $status >> 8,
    stdout => $stdout =~ /\A\{/ ? JSON::PP->new->decode($stdout) : $stdout,
    stderr => $stderr =~ s/0x[0-9a-f]+/0x.../gr,
  };
}

my $Missing = eval {
  require DBD::SQLite;
  1;
} ? undef : 'DBD::SQLite not installed';

# The servers and frameworks of scenarios, by the scenario's prefix
my %Needs = (
  plack  => 'Plack::Util',
  cgiapp => 'CGI::Application',
  fcgi   => 'FCGI',
  mojo   => 'Mojolicious',
);

describe 'The application observes itself as without the SDK' =>
  { skip => $Missing } => sub {
    # What it logs about failing to send is the SDK's
    it_each '%s, sending' =>
    [qw(end-sees monitor span-block monitor-fails span-block-fails sender
      callback-release plack-close plack-cleanup mojo-psgi-close cgiapp-run
      fcgi-accept)] => sub ($scenario) {
      my ($prefix) = $scenario =~ /\A([a-z]+)/;
      my $needs = $Needs{$prefix};
      return pass "needs $needs" if $needs && !eval "require $needs; 1";
      my ($with, $without) = map { host($_, $scenario) } 1, 0;
      delete $_->{stderr} for $with, $without;
      is_deeply [$with, ref $with->{stdout}], [$without, 'HASH'];
      };

    # What it prints as JSON, as a hash
    it_each '%s' => [qw(api sig no-warnings dash-w input-line)] =>
    sub ($scenario) {
      my ($with, $without) = map { host($_, $scenario) } 1, 0;
      is_deeply [$with, ref $with->{stdout}], [$without, 'HASH'];
    };

    it_each '%s' =>
    [qw(die-errno die-status die-object exit end-exit end-status)] =>
    sub ($scenario) {
      is_deeply host(1, $scenario), host(0, $scenario);
    };

    it 'named' => sub {
      return pass 'needs Mojolicious' unless eval { require Mojolicious; 1 };
      is_deeply host(1, 'named'), host(0, 'named');
    };
  };

runtests;
