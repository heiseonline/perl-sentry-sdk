use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Errno          ();
use Local::Capture qw(stderr_of);
use Sentry::Internal::Integration;
use Sentry::Integration::Base;
use Sentry::Instrumentation::Patcher ();
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Internal::SdkIo qw(as_sdk_io);

{

  package My::Library;
  $INC{'My/Library.pm'} = __FILE__;

  our $VERSION = 1;

  sub fetch ($class) { return 'original' }

  sub fill { $_[1] = 'filled'; return }

  sub errno ($class) { return 0+ $! }
}

{

  package My::Passing;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install ($self) {
    $self->patch('My::Library', 'My::Library', 'fill',
      sub { my (undef, $orig) = @_; return $orig->(@_[2 .. $#_]) });
  }
}

{

  # Relies on more than it patches, e.g. private methods
  package My::Fragile;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  has method => 'fetch';

  sub install ($self) {
    $self->patch('My::Library', 'My::Library', $self->method,
      sub ($integration, $orig, @args) { return 'wrapped' });
  }

  sub incompatibility ($self, $module) {
    return My::Library->VERSION < 2 ? 'My::Library too old' : undef;
  }
}

describe 'An integration whose preconditions fail' => sub {
  before each => sub {
    Sentry::Instrumentation::Patcher::restore_all();
    Sentry::Internal::Integration->reset_installed;
    Sentry::Integration::Base->_reset_disabled;
  };

  it 'is disabled with one warning and leaves the code alone' => sub {
    my $stderr = stderr_of {
      Sentry::SDK->init({
        dsn                  => 'https://key@example.com/1',
        default_integrations => 0,
        integrations         => [My::Fragile->new],
      });
      My::Fragile->new->setup_once;
    };

    is_deeply [
      My::Library->fetch, My::Fragile->is_disabled,
      [$stderr =~ /(My::Fragile disabled: My::Library too old)/g]
      ],
      ['original', 1, ['My::Fragile disabled: My::Library too old']];
  };

  it 'is disabled if the method to patch is missing' => sub {
    local $My::Library::VERSION = 2;
    my $stderr = stderr_of {
      My::Fragile->new(method => 'gone')->setup_once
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

    is_deeply [My::Library->fetch, My::Fragile->is_disabled],
      ['wrapped', !!0];
  };
};

describe 'A patched function' => sub {
  before each => sub {
    Sentry::Instrumentation::Patcher::restore_all();
    Sentry::Internal::Integration->reset_installed;
  };

  it "can assign to the caller's arguments" => sub {
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [My::Passing->new],
    });

    My::Library->fill(my $value);

    is $value, 'filled';
  };
};

{

  # Changes $! before it calls the original, as SDK code may
  package My::Clobbering;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install ($self) {
    $self->patch('My::Library', 'My::Library', 'errno',
      sub ($integration, $orig, @args) { $! = 0; return $orig->(@args) });
  }
}

describe 'The original of a patched function' => sub {
  before each => sub {
    Sentry::Instrumentation::Patcher::restore_all();
    Sentry::Internal::Integration->reset_installed;
  };

  it 'sees $! as the application left it' => sub {
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [My::Clobbering->new],
    });

    $! = Errno::ENOENT();
    is_deeply [My::Library->errno], [Errno::ENOENT()];
  };
};

describe "The SDK's own I/O" => sub {
  before each => sub {
    Sentry::Instrumentation::Patcher::restore_all();
    Sentry::Internal::Integration->reset_installed;
    Sentry::Integration::Base->_reset_disabled;
  };

  it 'is left alone by patched methods' => sub {
    local $My::Library::VERSION = 2;
    Sentry::SDK->init({
      dsn                  => 'https://key@example.com/1',
      default_integrations => 0,
      integrations         => [My::Fragile->new],
    });

    is_deeply [My::Library->fetch, as_sdk_io(sub { My::Library->fetch })],
      ['wrapped', 'original'];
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
