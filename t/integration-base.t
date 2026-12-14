use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Errno ();
use Local::Capture qw(stderr_of);
use Local::Result qw(is_result);
use Sentry::Internal::Integration;
use Sentry::Integration::Base;
use Sentry::Instrumentation::Patcher ();
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Internal::SdkIo qw(as_sdk_io);
use Sentry::Internal::Process ();
use Sentry::Result;

{
  package My::Library;
  $INC{'My/Library.pm'} = __FILE__;

  our $VERSION = 1;

  sub fetch($class) {
    return 'original';
  }

  sub fill {
    $_[1] = 'filled';
    return;
  }

  sub errno($class) {
    return 0 + $!;
  }
}

{
  package My::Passing;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install($self) {
    $self->patch('My::Library', 'My::Library', 'fill', {
      before => sub (@) { 'recorded' },
    });
  }
}

{
  # Relies on more than it patches, e.g. private methods
  package My::Fragile;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  has method => (default => 'fetch');

  sub install($self) {
    $self->patch('My::Library', 'My::Library', $self->method, {
      result => sub (@) { 'wrapped' },
    });
  }

  sub compatibility($self, $module) {
    return My::Library->VERSION >= 2
      ? Sentry::Integration::Base::COMPATIBLE
      : Sentry::Result->fail(
        Sentry::Integration::Base::UNSUPPORTED_VERSION,
        'My::Library ' . My::Library->VERSION,
      );
  }
}

{
  # Written before compatibility
  package My::Fragile::Legacy;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install($self) {
    $self->patch('My::Library', 'My::Library', 'fetch', {
      result => sub (@) { 'wrapped' },
    });
  }

  sub incompatibility($self, $module) {
    return My::Library->VERSION < 2 ? "My::Library too old\n" : undef;
  }
}

describe 'An integration whose preconditions fail' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'is disabled with one warning and leaves the code alone' => sub {
    my $stderr = stderr_of {
      Sentry::SDK->init({
        dsn => 'https://key@example.com/1',
        default_integrations => 0,
        integrations => [My::Fragile->new],
      });
      My::Fragile->new->setup_once;
    };

    is_deeply [My::Library->fetch, My::Fragile->is_disabled, $stderr],
      [
        'original',
        !!1,
        '[Sentry] WARNING: My::Fragile disabled: unsupported version:' .
          " My::Library 1\n",
      ];
  };

  it 'is disabled if the method to patch is missing' => sub {
    local $My::Library::VERSION = 2;
    my $stderr = stderr_of { My::Fragile->new(method => 'gone')->setup_once };

    is $stderr,
      '[Sentry] WARNING: My::Fragile disabled: missing methods:' .
        " My::Library::gone\n";
  };

  it 'is disabled for what incompatibility, which it overrode before, says' => sub {
    my $stderr = stderr_of { My::Fragile::Legacy->new->setup_once };

    is_deeply [My::Library->fetch, My::Fragile::Legacy->is_disabled, $stderr],
      [
        'original',
        !!1,
        '[Sentry] WARNING: My::Fragile::Legacy disabled: incompatible:' .
          " My::Library too old\n",
      ];
  };

  it 'still tells callers of incompatibility what compatibility says' => sub {
    is_deeply
      [
        My::Fragile->new->incompatibility('My::Library'),
        My::Passing->new->incompatibility('My::Library'),
      ],
      ['unsupported version: My::Library 1', undef];
  };

  it 'is disabled by a failure or a description only' => sub {
    is_deeply
      [
        map {
          my $why = $_;
          dies { My::Passing->disable($why) } =~
            /takes a failed Sentry::Result/;
        } undef, Sentry::Result->ok(1),
      ],
      [!!1, !!1];
  };

  it 'is disabled with a description, once' => sub {
    my $stderr = stderr_of {
      My::Passing->disable("its server is gone\n");
      My::Passing->disable('again');
    };

    is_deeply [My::Passing->is_disabled, $stderr],
      [!!1, "[Sentry] WARNING: My::Passing disabled: its server is gone\n"];
  };

  it 'works if they hold' => sub {
    local $My::Library::VERSION = 2;
    my $integration = My::Fragile->new;
    Sentry::SDK->init({
      dsn => 'https://key@example.com/1',
      default_integrations => 0,
      integrations => [$integration],
    });

    is_deeply
      [
        My::Library->fetch,
        My::Fragile->is_disabled,
        My::Fragile->new->compatibility('My::Library')->is_ok,
      ],
      ['wrapped', !!0, !!1];
  };
};

describe 'A patched function' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it "can assign to the caller's arguments" => sub {
    Sentry::SDK->init({
      dsn => 'https://key@example.com/1',
      default_integrations => 0,
      integrations => [My::Passing->new],
    });

    My::Library->fill(my $value);

    is $value, 'filled';
  };
};

{
  # Changes $! before it calls the original, as SDK code may
  package My::Clobbering;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub install($self) {
    $self->patch('My::Library', 'My::Library', 'errno', {
      before => sub (@) {
        $! = 0;
        'recorded';
      },
      after => sub (@) { $! = 0 },
    });
  }
}

describe 'The original of a patched function' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'sees $! as the application left it' => sub {
    Sentry::SDK->init({
      dsn => 'https://key@example.com/1',
      default_integrations => 0,
      integrations => [My::Clobbering->new],
    });

    $! = Errno::ENOENT();
    is_deeply [My::Library->errno], [Errno::ENOENT()];
  };
};

describe "The SDK's own I/O" => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'is left alone by patched methods' => sub {
    local $My::Library::VERSION = 2;
    Sentry::SDK->init({
      dsn => 'https://key@example.com/1',
      default_integrations => 0,
      integrations => [My::Fragile->new],
    });

    is_deeply [My::Library->fetch, as_sdk_io(sub { My::Library->fetch })],
      ['wrapped', 'original'];
  };
};

{
  # A module that does not compile, as a file of a newer SDK installed
  # under a running process may not with the SDK it has in memory
  my %broken = ('My/Broken/Instrumentation.pm' => <<~'PERL');
    package My::Broken::Instrumentation;
    use strict;
    my $value = bareword_of_another_version;
    1;
    PERL
  unshift @INC, sub ($, $file) {
    my $source = $broken{$file} // return;
    open my $fh, '<', \$source or die $!;
    return $fh;
  };

  package My::Unloadable;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  sub instrumentation_class($class) {
    'My::Broken::Instrumentation';
  }

  sub install($self) {
    $self->patch('My::Library', 'My::Library', 'fetch', {
      before => sub ($integration, $context, @) {
        $integration->instrumentation($context);
        return 'recorded';
      },
    });
    $self->patch('My::Library', 'My::Library', 'fill', {
      around => sub ($integration, $context, $orig, @args) {
        $integration->instrumentation($context);
        return $orig->(@args);
      },
    });
  }
}

describe 'An integration whose instrumentation class cannot be loaded' => sub {
  before each => sub { Sentry::Internal::Process->reset_for_tests };

  it 'is disabled at init with one warning, and its calls work' => sub {
    my @results;
    my $stderr = stderr_of {
      Sentry::SDK->init({
        dsn => 'https://key@example.com/1',
        default_integrations => 0,
        integrations => [My::Unloadable->new],
      });
      for (1 .. 2) {
        push @results, scalar eval { My::Library->fetch } // "died: $@";
        push @results,
          scalar eval {
            My::Library->fill(my $value);
            $value;
          } // "died: $@";
      }
    };

    is_deeply
      [
        \@results,
        My::Unloadable->is_disabled,
        [$stderr =~ /^\[Sentry\] (.*) at \S+ line \d+\.$/mg],
      ],
      [
        [('original', 'filled') x 2],
        !!1,
        [
          'WARNING: My::Unloadable disabled: cannot load: Bareword' .
            ' "bareword_of_another_version" not allowed while "strict subs"' .
            ' in use',
        ],
      ];
  };
};

describe 'requires_api()' => sub {
  it 'fails with the missing methods' => sub {
    is_result
      [
        Sentry::Integration::Base::requires_api(
          ['My::Library', qw(fetch store)],
          ['My::Nothing', 'new'],
        ),
        Sentry::Integration::Base::requires_api(['My::Library', 'fetch']),
      ],
      [
        Sentry::Result->fail(
          'missing methods',
          'My::Library::store My::Nothing::new',
        ),
        Sentry::Result->ok(!!1),
      ];
  };
};

describe 'missing_api()' => sub {
  it 'describes the missing methods' => sub {
    is_deeply
      [
        Sentry::Integration::Base::missing_api(
          ['My::Library', qw(fetch store)],
          ['My::Nothing', 'new'],
        ),
        Sentry::Integration::Base::missing_api(['My::Library', 'fetch']),
      ],
      ['missing My::Library::store My::Nothing::new', undef];
  };
};

runtests;
