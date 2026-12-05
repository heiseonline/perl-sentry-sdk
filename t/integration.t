use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Errno         ();
use LWP::UserAgent;
use Sentry::Client;
use Sentry::Integration;
use Sentry::Integration::Base;
use Sentry::Integration::Patcher ();
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Tracing::Span;
use Sentry::Util qw(as_sdk_io);

{

  package My::PlainIntegration;
  use parent -norequire, 'Sentry::Integration::Base';

  sub arguments ($class) { ($class->SUPER::arguments, 'ttl') }
}

{

  package My::Integration;
  use Sentry::Base 'Sentry::Integration::Base';

  has calls   => 0;
  has clients => sub { [] };

  sub setup_once ($self, @) {
    $self->calls($self->calls + 1);
  }

  sub setup ($self, $client) {
    push $self->clients->@*, $client;
  }
}

{

  package My::Hinting;
  use Sentry::Base 'Sentry::Integration::Base';

  sub setup_once       ($self, @) { }
  sub missing_dsn_hint ($self)    {'set it in the panel'}
}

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
  use Sentry::Base 'Sentry::Integration::Base';

  sub install ($self) {
    $self->patch('My::Library', 'My::Library', 'fill',
      sub { my (undef, $orig) = @_; return $orig->(@_[2 .. $#_]) });
  }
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

    is_deeply [My::Library->fetch, My::Fragile->is_disabled],
      ['wrapped', !!0];
  };
};

describe 'disabled_integrations' => sub {
  it 'leaves out the given default and custom integrations' => sub {
    my $custom = My::Integration->new;
    my $client = Sentry::Client->new(
      _options => {
        integrations          => [$custom],
        disabled_integrations => ['Sentry::Integration::DBI', $custom],
      }
    );
    my %classes = map { (ref $_ => 1) } $client->integrations->@*;

    is_deeply [
      @classes{qw(Sentry::Integration::DBI My::Integration)},
      $classes{'Sentry::Integration::Redis'}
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
    my $stderr = capture_stderr {
      Sentry::Client->new(_options => {@options})->integrations for 1 .. 2;
    };

    is $stderr,
        '[Sentry] WARNING: Ignoring disabled integration'
      . ' Sentry::Integration::DBl: not an integration of the SDK or of the'
      . " option integrations\n";
  };
};

describe 'An integration' => sub {
  before each => sub {
    Sentry::Integration->reset_installed;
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

    is_deeply {%$integration}, { ttl => 5, tracing => 0 };
  };

  it 'explains a missing DSN, which init then warns about once' => sub {
    my @options
      = (default_integrations => 0, integrations => [My::Hinting->new]);
    my $stderr = capture_stderr { Sentry::SDK->init({@options}) for 1 .. 2 };

    is $stderr, "[Sentry] WARNING: Sentry::SDK sends nothing: it has no DSN."
      . " set it in the panel\n";
  };
};

describe 'in_span()' => sub {
  it "keeps the code's \$! and \$?, whatever the SDK does afterwards" => sub {
    my $integration = My::Integration->new;
    my @status      = do {
      $integration->in_span(
        { op => 'test' },
        sub ($) { ($!, $?) = (Errno::ENOENT(), 256) },
        sub (@) { ($!, $?) = (0, 0) }
      );
      (0+ $!, $?);
    };

    is_deeply \@status, [Errno::ENOENT(), 256];
  };

  context 'with code that dies inside nested spans' => sub {
    my ($parent, @handled, @statuses, $error);

    before each => sub {
      Sentry::Scope->_reset;
      Sentry::Scope->get_global_scope->set_client(Sentry::Client->new);
      $parent = Sentry::Tracing::Span->new;
      Sentry::Scope->get_current_scope->set_span($parent);
      (@handled, @statuses) = ();

      my $integration = My::Integration->new;
      local $SIG{__DIE__} = sub ($message) { push @handled, $message };
      my $nested = sub ($op, $code) {
        $integration->in_active_span({ op => $op },
          $code, sub ($span, $error, @) { push @statuses, [$op, $error] });
      };
      $error = eval {
        $nested->(
          outer => sub ($) {
            $nested->(inner => sub ($) { die "failed\n" });
          }
        );
        1;
      } ? undef : $@;
    };

    it "runs the application's die handler once" => sub {
      is_deeply [\@handled, $error], [["failed\n"], "failed\n"];
    };

    it 'finishes every span as failed, innermost first' => sub {
      my ($outer) = $parent->spans->@*;
      my ($inner) = $outer->spans->@*;
      is_deeply [
        \@statuses,
        [map { [$_->status, defined $_->timestamp] } $outer, $inner]
        ],
        [
          [[inner => "failed\n"],   [outer => "failed\n"]],
          [['internal_error', !!1], ['internal_error', !!1]]
        ];
    };
  };

  it "leaves \$@ to the caller's code, as without the SDK" => sub {
    my $integration = My::Integration->new;
    my @seen;
    $@ = "earlier\n";
    $integration->in_span({ op => 'test' }, sub ($) { push @seen, $@ });
    push @seen, $@;
    $integration->in_span(
      { op => 'test' },
      sub ($) {
        eval { die "inner\n" }
      }
    );
    push @seen, $@;

    is_deeply \@seen, ["earlier\n", "earlier\n", "inner\n"];
  };

  it 'keeps the calling context' => sub {
    my $integration = My::Integration->new;
    my @contexts;
    my $code   = sub ($) { push @contexts, wantarray; return (1, 2) };
    my @list   = $integration->in_span({ op => 'test' }, $code);
    my $scalar = $integration->in_span({ op => 'test' }, $code);
    $integration->in_span({ op => 'test' }, $code);

    is_deeply [\@contexts, \@list, $scalar], [[!!1, !!0, undef], [1, 2], 2];
  };
};

describe 'in_active_span()' => sub {
  my $parent;

  before each => sub {
    Sentry::Scope->_reset;
    Sentry::Scope->get_global_scope->set_client(Sentry::Client->new);
    $parent = Sentry::Tracing::Span->new;
    Sentry::Scope->get_current_scope->set_span($parent);
  };

  it 'makes its span the active one while the code runs' => sub {
    my $integration = My::Integration->new;
    my $finished;
    my ($span, $active) = $integration->in_active_span(
      { op => 'outer' },
      sub ($span) { ($span, Sentry::Scope->get_active_span) },
      sub ($span, $error, @result) { $finished = [$error, @result] },
    );

    is_deeply [
      $active == $span,                          $span->parent_span_id,
      Sentry::Scope->get_active_span == $parent, $finished,
      ],
      [!!1, $parent->span_id, !!1, [undef, $span, $active]];
  };

  it 'calls the code and on_finish without a span when not tracing' => sub {
    my $integration = My::Integration->new(tracing => 0);
    my @calls;
    my $result = $integration->in_active_span(
      { op => 'outer' },
      sub ($span) { push @calls, [$span, Sentry::Scope->get_active_span]; 7 },
      sub ($span, $error, @result) { push @calls, [$span, $error, @result] },
    );

    is_deeply [$result, @calls], [7, [undef, $parent], [undef, undef, 7]];
  };
};

describe 'A patched function' => sub {
  before each => sub {
    Sentry::Integration::Patcher::restore_all();
    Sentry::Integration->reset_installed;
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
  use Sentry::Base 'Sentry::Integration::Base';

  sub install ($self) {
    $self->patch('My::Library', 'My::Library', 'errno',
      sub ($integration, $orig, @args) { $! = 0; return $orig->(@args) });
  }
}

describe 'The original of a patched function' => sub {
  before each => sub {
    Sentry::Integration::Patcher::restore_all();
    Sentry::Integration->reset_installed;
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
    Sentry::Integration::Patcher::restore_all();
    Sentry::Integration->reset_installed;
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
