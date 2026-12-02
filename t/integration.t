use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use LWP::UserAgent;
use Sentry::Integration;
use Sentry::Integration::Base;
use Sentry::Integration::Patcher ();
use Sentry::SDK;

{

  package My::Integration;
  use Sentry::Base 'Sentry::Integration::Base';

  has calls => 0;

  sub setup_once ($self, @) {
    $self->calls($self->calls + 1);
  }
}

{

  package My::Library;
  $INC{'My/Library.pm'} = __FILE__;

  our $VERSION = 1;

  sub fetch ($class) { return 'original' }
}

{

  # Relies on more than it patches, e.g. private methods
  package My::Fragile;
  use Sentry::Base 'Sentry::Integration::Base';

  has method => 'fetch';

  sub install ($self) {
    $self->patch('My::Library', 'My::Library', $self->method,
      sub ($integration, $orig, @args) { return 'wrapped' });
  }

  sub incompatibility ($self, $module) {
    return My::Library->VERSION < 2 ? 'My::Library too old' : undef;
  }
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

describe 'An integration whose preconditions fail' => sub {
  before each => sub {
    Sentry::Integration::Patcher::restore_all();
    Sentry::Integration->reset_installed;
    Sentry::Integration::Base->_reset_disabled;
  };

  it 'is disabled with one warning and leaves the code alone' => sub {
    my $stderr = capture_stderr {
      Sentry::SDK->init({
        dsn                  => 'https://key@example.com/1',
        default_integrations => 0,
        integrations         => [My::Fragile->new],
      });
      My::Fragile->new->setup_once(sub { });
    };

    is_deeply [
      My::Library->fetch, My::Fragile->is_disabled,
      [$stderr =~ /(My::Fragile disabled: My::Library too old)/g]
      ],
      ['original', 1, ['My::Fragile disabled: My::Library too old']];
  };

  it 'is disabled if the method to patch is missing' => sub {
    local $My::Library::VERSION = 2;
    my $stderr = capture_stderr {
      My::Fragile->new(method => 'gone')->setup_once(sub { })
    };

    like $stderr, qr/My::Fragile disabled: missing My::Library::gone/;
  };

  it 'works if they hold' => sub {
    local $My::Library::VERSION = 2;
    my $integration = My::Fragile->new;
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [$integration],
    });

    is_deeply [My::Library->fetch, My::Fragile->is_disabled], ['wrapped', 0];
  };
};

describe 'missing_api()' => sub {
  it 'describes the missing methods' => sub {
    is_deeply [
      Sentry::Integration::Base::missing_api(
        ['My::Library', qw(fetch store)],
        ['My::Nothing', 'new']
      ),
      Sentry::Integration::Base::missing_api(['My::Library', 'fetch']),
      ],
      ['missing My::Library::store My::Nothing::new', undef];
  };
};

runtests;
