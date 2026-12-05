use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny   qw(capture_stderr);
use Errno           ();
use Local::Recorded qw(sent_spans start_root_span);
use Sentry::Client;
use Sentry::Integration;
use Sentry::Integration::Base;
use Sentry::Integration::Patcher ();
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Tracing::Span;
use Sentry::Transport::Memory;
use Sentry::Util qw(as_sdk_io);

{

  package My::Integration;
  use Sentry::Base 'Sentry::Integration::Base';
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
    my $stderr = capture_stderr {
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
      Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
        _options => {
          traces_sample_rate => 1,
          transport          => Sentry::Transport::Memory->new,
        }
      ));
      $parent = start_root_span();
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

    it 'ends every span as failed, innermost first' => sub {
      is_deeply [
        \@statuses,
        [
          map { [$_->{name}, $_->{status}, $_->{parent_span_id}] }
            sent_spans()->@*
        ]
        ],
        [
          [[inner => "failed\n"], [outer => "failed\n"]],
          [
            ['inner', 'error', sent_spans()->[1]{span_id}],
            ['outer', 'error', "@{[ $parent->span_id ]}"]
          ]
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
