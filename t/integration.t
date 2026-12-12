use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(stderr_of);
use HTTP::Tiny;
use LWP::UserAgent;
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::Internal::Integration;
use Sentry::Integration::Base;
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Internal::Process ();

{

  package My::PlainIntegration;
  use parent -norequire, 'Sentry::Integration::Base';

  sub arguments ($class) { ($class->SUPER::arguments, 'ttl') }
}

{

  package My::Integration;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  has calls   => (is => 'rw',   default => 0);
  has clients => (is => 'lazy', default => sub { [] });

  sub setup_once ($self) {
    $self->calls($self->calls + 1);
  }

  sub setup ($self, $client) {
    push $self->clients->@*, $client;
  }
}

{

  package My::Hinting;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub setup_once       ($self) { }
  sub missing_dsn_hint ($self) {'set it in the panel'}
}

describe 'default_integrations => 0' => sub {
  it 'installs only the custom integrations' => sub {
    my $original_request = LWP::UserAgent->can('simple_request');
    my $custom           = My::Integration->new;

    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [$custom],
    });

    is_deeply [
      $SIG{__DIE__},
      LWP::UserAgent->can('simple_request') == $original_request,
      $custom->calls
      ],
      [undef, 1, 1];
  };
};

describe 'disabled_integrations' => sub {
  it 'leaves out the given default and custom integrations' => sub {
    my $custom = My::Integration->new;
    my $client = Sentry::Client->new(
      options => {
        integrations          => [$custom],
        disabled_integrations => ['Sentry::Integration::HttpTiny', $custom],
      }
    );
    my %classes = map { (ref $_ => 1) }
      Sentry::Internal::Client::Cores->of($client)->integrations->all;

    # Of the modules this test loaded
    is_deeply [
      @classes{qw(Sentry::Integration::HttpTiny My::Integration)},
      $classes{'Sentry::Integration::LwpUserAgent'}
      ],
      [undef, undef, 1];
  };

  it 'warns once about a class that is no integration in use' => sub {
    my @options = (
      integrations          => [My::Integration->new],
      disabled_integrations => [
        'My::Integration',                       'Sentry::Integration::DBI',
        'Sentry::Integration::FunctionsToTrace', 'Sentry::Integration::DBl'
      ],
    );
    my $stderr = stderr_of {
      Sentry::Internal::Client::Cores->of(
        Sentry::Client->new(options => {@options}))->integrations
        for 1 .. 2;
    };

    is $stderr,
        '[Sentry] WARNING: Ignoring disabled integration'
      . ' Sentry::Integration::DBl: not an integration of the SDK or of the'
      . " option integrations\n";
  };
};

describe 'An integration' => sub {
  before each => sub {
    Sentry::Internal::Process->reset_for_tests;
  };

  it 'is installed once per process and set up for every client' => sub {
    my $integration = My::Integration->new;
    my @options     = (
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [$integration],
    );
    Sentry::SDK->init({@options}) for 1 .. 2;

    is_deeply [$integration->calls, scalar $integration->clients->@*], [1, 2];
  };

  # A global one would also run for the events of clients without the
  # integration: they process events with process_event instead
  it 'of the SDK adds no global event processor' => sub {
    Sentry::Internal::Integration->setup([
      map { Sentry::Internal::Integration->load($_); $_->new }
        Sentry::Internal::Integration->default_classes
    ]);

    is_deeply Sentry::Scope::get_global_event_processors(), [];
  };

  it 'dies on arguments that are no attribute, methods included' => sub {
    my $error = eval {
      My::Integration->new(
        breadcrumb => 0,
        cals       => 1,
        name       => 'x',
        setup      => 1
      );
      1;
    } ? undef : $@;

    like $error,
      qr/\A\QMy::Integration: unknown arguments breadcrumb cals name setup at ${\ __FILE__} line \E\d+\.$/;
  };

  it 'takes the arguments an integration adds' => sub {
    my $integration = My::PlainIntegration->new(ttl => 5, tracing => 0);

    is_deeply {%$integration}, { ttl => 5, tracing => 0, breadcrumbs => !!1 };
  };

  it 'explains a missing DSN, which init then warns about once' => sub {
    my @options
      = (default_integrations => 0, integrations => [My::Hinting->new]);
    my $stderr = stderr_of { Sentry::SDK->init({@options}) for 1 .. 2 };

    is $stderr, "[Sentry] WARNING: Sentry::SDK sends nothing: it has no DSN."
      . " set it in the panel\n";
  };
};

runtests;
