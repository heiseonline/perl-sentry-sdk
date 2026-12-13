use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::SDK;
use Sentry::Transport::Memory;
use Sentry::Internal::Transport::Queue;
use Sentry::Internal::Process ();

my $transport;

sub init(%options) {
  $transport = Sentry::Transport::Memory->new;
  Sentry::SDK->init({ transport => $transport, %options });
  return;
}

# The modules of the event captured with %event
sub modules_sent(%event) {
  Sentry::SDK->capture_event({ message => 'oops', %event });
  return $transport->events->[-1]{modules};
}

# A module as loaded by require
sub load($module, $version) {
  my $file = ($module =~ s{::}{/}gr) . '.pm';
  $INC{$file} = __FILE__;
  no strict 'refs'; ## no critic (TestingAndDebugging::ProhibitNoStrict)
  ${"${module}::VERSION"} = $version if defined $version;
  return;
}

# Spec: foundations/client/integrations/modules
describe 'Sentry::Integration::Modules' => sub {
  before each => sub { init() };

  after each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'sends the modules loaded with their versions' => sub {
    load('Local::Versioned', '1.2');
    load('Local::Unversioned', undef);
    my $modules = modules_sent();

    is_deeply
      [
        $modules->{'Local::Versioned'},
        exists $modules->{'Local::Unversioned'},
        $modules->{'Sentry::SDK'},
        $modules->{'Test::More'},
      ],
      ['1.2', !!0, "$Sentry::SDK::VERSION", "$Test::More::VERSION"];
  };

  it 'sends modules loaded after the last event' => sub {
    my $before = modules_sent();
    load('Local::Later', 'v1.2.3');

    is_deeply
      [exists $before->{'Local::Later'}, modules_sent()->{'Local::Later'}],
      [!!0, 'v1.2.3'];
  };

  # A module still compiling when an event is captured has no version yet
  it 'sends the version a module got after the last event' => sub {
    load('Local::Compiling', undef);
    my $before = modules_sent();
    $Local::Compiling::VERSION = '0.5';

    is_deeply
      [
        exists $before->{'Local::Compiling'},
        modules_sent()->{'Local::Compiling'},
      ],
      [!!0, '0.5'];
  };

  it 'leaves the packages of modules without version as they are' => sub {
    load('Local::Plain', undef);
    modules_sent();

    ok !exists $Local::Plain::{VERSION};
  };

  it 'leaves the modules an event has as they are' => sub {
    load('Local::Given', '2.0');

    is_deeply
      [
        map {
          modules_sent(modules => {
            'Local::Given' => '1.0',
            Extra => 'x',
          })->{$_}
        } 'Local::Given', 'Extra',
      ],
      ['1.0', 'x'];
  };

  it 'leaves feedback without modules' => sub {
    Sentry::SDK->capture_feedback({ message => 'great' });

    is_deeply [map { $_->{modules} } $transport->feedback->@*], [undef];
  };

  it 'sends no modules once disabled' => sub {
    init(disabled_integrations => ['Sentry::Integration::Modules']);

    is modules_sent(), undef;
  };
};

runtests;
