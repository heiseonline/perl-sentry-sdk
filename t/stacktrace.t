use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Cwd qw(getcwd);
use File::Find ();
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use Fixture::Stacktrace ();
use Sentry::Internal::AtExit;
use Sentry::Internal::Guard;
use Sentry::Internal::JSON qw(decode_json encode_json json_false json_true);
use Sentry::Scope;
use Sentry::Internal::Stacktrace;
use Sentry::Internal::Stacktrace::TemplateFile;
use Sentry::Internal::Stacktrace::Origin;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Integration::DieHandler;

Sentry::Internal::Stacktrace->register_frame_filter(
  'My::Plugin',
  kind => Sentry::Internal::Stacktrace::SDK_CODE,
  file => '/sdk/My/Plugin.pm',
);
Sentry::Internal::Stacktrace->register_frame_filter(
  'My::Helper',
  kind => Sentry::Internal::Stacktrace::HELPER_CODE,
);

sub summary($stacktrace) {
  return [map { [$_->module, $_->line, $_->function] } $stacktrace->frames->@*];
}

# The frames as sent, of an application in /app with libraries in /perl/lib
sub payloads(@caller_frames) {
  my $stacktrace = Sentry::Internal::Stacktrace->new(
    origin => Sentry::Internal::Stacktrace::Origin->new(
      project_root => '/app',
      library_dirs => ['/perl/lib'],
    ),
    caller_frames => \@caller_frames,
  );
  return [map { $_->to_payload } $stacktrace->frames->@*];
}

# A file that does not exist has empty source lines
my $no_source = {
  pre_context => [],
  context_line => undef,
  post_context => [],
};
my $script = { filename => 'script', abs_path => '/app/script', %$no_source };

describe 'Sentry::Internal::Stacktrace' => sub {
  # Paths relative to the project root, or regexes
  it 'leaves out the source of files of source_context_exclude' => sub {
    my $root = tempdir(CLEANUP => 1);
    make_path("$root/conf", "$root/lib");
    my @files =
      map { "$root/$_" } qw(conf/Db.pm conference.pm lib/Secrets.pm lib/App.pm);
    for my $file (@files) {
      open my $handle, '>', $file or die "$file: $!";
      print {$handle} "my \$x = 1;\n";
      close $handle or die "$file: $!";
    }
    my $stacktrace = Sentry::Internal::Stacktrace->new(
      origin => Sentry::Internal::Stacktrace::Origin->new(
        project_root => $root,
      ),
      source_context_exclude => [
        'conf/',
        qr/Secrets\.pm\z/,
        "$root/lib/App.pm",
      ],
      caller_frames => [map { ['main', $_, 1, 'main::run'] } reverse @files],
    );

    is_deeply [map { $_->to_payload->{context_line} } $stacktrace->frames->@*],
      [undef, 'my $x = 1;', undef, undef];
  };

  my $origin;

  before each => sub {
    $origin = Sentry::Internal::Stacktrace::Origin->new(project_root => '/app');
  };

  describe 'frames' => sub {
    it 'names the subroutine containing each line, outermost first' => sub {
      # die in My::App::inner, called by My::App::outer, called by the script
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'Some::Handler::__ANON__'],
          ['My::App', '/app/lib/My/App.pm', 7, 'My::App::inner'],
          ['main', '/app/script', 12, 'My::App::outer'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 12, undef],
        ['My::App', 7, 'My::App::outer'],
        ['My::App', 3, 'My::App::inner'],
      ];
    };

    # https://develop.sentry.dev/sdk/data-model/event-payloads/stacktrace/:
    # a deep recursion would make the event too big to be accepted
    it 'keeps the outermost and innermost 500 frames of a deeper stack' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          map {
            ['My::App', '/app/lib/My/App.pm', $_, 'My::App::recurses']
          } reverse 1 .. 1200,
        ],
      );

      is_deeply [map { $_->line } $stacktrace->frames->@*],
        [1 .. 500, 701 .. 1200];
    };

    # The frame of an eval block repeats the place of the eval
    it 'attributes code in eval blocks to the enclosing subroutine' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::App::inner'],
          ['My::App', '/app/lib/My/App.pm', 3, '(eval)', 0, undef, undef],
          ['main', '/app/script', 9, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 9, undef],
        ['My::App', 3, 'My::App::run'],
      ];
    };

    # As Moose calls them: the method's wrapper calls the modifiers
    it 'names Moose method modifiers after the method they wrap' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::Order', '/app/lib/My/Order.pm', 5, 'My::Order::total'],
          [
            'Class::MOP::Method::Wrapped',
            '/perl/Class/MOP/Method/Wrapped.pm',
            92,
            'Class::MOP::Class:::around',
          ],
          [
            'Class::MOP::Method::Wrapped',
            '/perl/Class/MOP/Method/Wrapped.pm',
            100,
            'My::Order::_wrapped_total',
          ],
          ['main', '/app/script', 9, 'My::Order::total'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 9, undef],
        ['Class::MOP::Method::Wrapped', 100, 'My::Order::total'],
        ['Class::MOP::Method::Wrapped', 92, 'My::Order::_wrapped_total'],
        ['My::Order', 5, 'My::Order::total (around)'],
      ];
    };

    it 'keeps the frames of eval strings' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', '(eval 5)', 1, 'My::App::inner'],
          ['My::App', '/app/lib/My/App.pm', 3, '(eval)', 0, undef, 'inner()'],
          ['main', '/app/script', 9, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 9, undef],
        ['My::App', 3, 'My::App::run'],
        ['My::App', 1, 'My::App::run'],
      ];
    };

    it 'leaves out the frames of real eval blocks' => sub {
      my $stacktrace = Fixture::Stacktrace::calls_from_caller_in_eval();

      my $file = File::Spec->rel2abs($INC{'Fixture/Stacktrace.pm'});
      is_deeply
        [
          map { [$_->abs_path, $_->line, $_->function] }
            grep { $_->abs_path eq $file }
            $stacktrace->frames->@*,
        ],
        [[$file, 17, 'Fixture::Stacktrace::calls_from_caller_in_eval']];
    };

    # Sentry groups by module where a frame has one, else by the file's
    # base name. These packages are named after the encoded path of the file
    # (and the handler class), so no module: issues per script, the same in
    # every deploy directory.
    my %generated = (
      'a .psgi file' => [
        'Plack::Sandbox::_2fapp_2frelease_2d42_2fapp_2epsgi',
        '/app/release-42/app.psgi',
        'Plack::Sandbox',
      ],
      'a Registry script' => [
        'ModPerl::ROOT::ModPerl::Registry::app_release_2d42_report_2epl',
        '/app/release-42/report.pl',
        'ModPerl::ROOT::ModPerl::Registry',
      ],
      'a script of CGI::Compile' => [
        'CGI::Compile::ROOT::app_release_2d42_report_2ecgi',
        '/app/release-42/report.cgi',
        'CGI::Compile::ROOT',
      ],
    );
    for my $kind (sort keys %generated) {
      # Try::Tiny names its blocks "<package>::try {...} "
      for my $name ('handler', '__ANON__', 'try {...} ') {
        it "gives the frames of $kind no module ($name)" => sub {
          my ($package, $file, $stable) = $generated{$kind}->@*;
          my $stacktrace = Sentry::Internal::Stacktrace->new(
            origin => $origin,
            caller_frames => [
              [$package, $file, 3, "${package}::helper"],
              [$package, $file, 9, "${package}::$name"],
              ['Some::Server', '/lib/Some/Server.pm', 145, 'Some::Server::run'],
            ],
          );

          is_deeply
            [
              map {
                [$_->module, $_->filename, $_->line, $_->function]
              } $stacktrace->frames->@*,
            ],
            [
              ['Some::Server', '/lib/Some/Server.pm', 145, undef],
              [
                undef,
                'release-42/' . ($file =~ s{.*/}{}r),
                9,
                'Some::Server::run',
              ],
              [
                undef,
                'release-42/' . ($file =~ s{.*/}{}r),
                3,
                "${stable}::$name",
              ],
            ];
        };
      }
    }

    # Mojolicious names the proxy class of a helper namespace after the
    # address of the renderer, which differs per start
    it 'names the methods of Mojolicious helper namespaces stably' => sub {
      my $proxy =
        'Mojolicious::Renderer::Helpers::' . '0123456789abcdef0123456789abcdef';
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          [
            'Mojolicious::Renderer',
            '/lib/Mojolicious/Renderer.pm',
            76,
            'My::Helpers::__ANON__',
          ],
          ['My::App', '/app/lib/My/App.pm', 7, "${proxy}::exception"],
          ['main', '/app/script', 9, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 9, undef],
        ['My::App', 7, 'My::App::run'],
        [
          'Mojolicious::Renderer',
          76,
          'Mojolicious::Renderer::Helpers::exception',
        ],
      ];
    };

    it 'names the methods of helper namespaces as Mojolicious makes them' => sub {
      return pass 'needs Mojolicious' unless eval {
        require Mojolicious;
        1;
      };
      my $renderer = Mojolicious->new->renderer;
      $renderer->add_helper('my.trace' => sub ($) {
        Sentry::Internal::Stacktrace->from_caller;
      });
      my $stacktrace = $renderer->get_helper('my')->(undef)->trace;

      is_deeply
        [
          grep { /::Helpers::/ }
            map { $_->function // () }
            $stacktrace->frames->@*,
        ],
        ['Mojolicious::Renderer::Helpers::trace'];
    };

    it 'leaves out frames of the SDK and of helpers' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          [
            'Sentry::Internal::Stacktrace::Origin',
            '/sdk/Sentry/Internal/Stacktrace/Origin.pm',
            1,
            'Sentry::Internal::Stacktrace::Origin::x',
          ],
          ['My::Helper', '/lib/My/Helper.pm', 2, 'main::__ANON__'],
          ['My::App', '/app/lib/My/App.pm', 3, 'My::Helper::call'],
          ['My::Plugin', '/sdk/My/Plugin.pm', 4, 'My::App::handler'],
          ['main', '/app/script', 5, 'My::Plugin::x'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 5, undef],
        ['My::App', 3, 'My::App::handler'],
      ];
    };

    it 'leaves out the files of code of the SDK outside Sentry::' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::Error::throw'],
          ['My::App', '/sdk/My/Plugin.pm', 4, 'My::App::go'],
          ['main', '/app/script', 5, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 5, undef],
        ['My::App', 3, 'My::App::go'],
      ];
    };

    # Integrations loaded after the first error register theirs then
    it 'leaves out the files of code of the SDK registered later' => sub {
      my $trace = sub {
        Sentry::Internal::Stacktrace->new(origin => $origin, caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::Error::throw'],
          ['My::App', '/sdk/My/Late.pm', 4, 'My::App::go'],
          ['main', '/app/script', 5, 'My::App::run'],
        ]);
      };
      my $before = summary($trace->());
      Sentry::Internal::Stacktrace->register_frame_filter(
        'My::Late',
        kind => Sentry::Internal::Stacktrace::SDK_CODE,
        file => '/sdk/My/Late.pm',
      );

      is_deeply [$before, summary($trace->())],
        [
          [
            [undef, 5, undef],
            ['My::App', 4, 'My::App::run'],
            ['My::App', 3, 'My::App::go'],
          ],
          [[undef, 5, undef], ['My::App', 3, 'My::App::go']],
        ];
    };

    # As exception objects with a trace of their own may name them: with
    # the package of the called subroutine instead of the calling code's
    it 'leaves out frames in files of the SDK whatever their package' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::Error::throw'],
          ['My::App', $INC{'Sentry/Internal/Stacktrace.pm'}, 4, 'My::App::go'],
          ['Some::Framework', '/app/script', 5, 'Some::Framework::run'],
        ],
      );

      is_deeply summary($stacktrace), [
        ['Some::Framework', 5, undef],
        ['My::App', 3, 'My::App::go'],
      ];
    };

    # Only the SDK's own modules are noise, not everything named Sentry
    it 'keeps application code named like the SDK' => sub {
      local $INC{'Sentry/Shop/Helper.pm'} = '/app/lib/Sentry/Shop/Helper.pm';
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', $INC{'Sentry/Shop/Helper.pm'}, 1, 'My::App::helper'],
          [
            'Sentry::Shop::Order',
            '/app/lib/Sentry/Shop/Order.pm',
            2,
            'My::App::go',
          ],
          ['main', '/app/script', 3, 'Sentry::Shop::Order::place'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 3, undef],
        ['Sentry::Shop::Order', 2, 'Sentry::Shop::Order::place'],
        ['My::App', 1, 'My::App::go'],
      ];
    };

    # Also those that share the module of another package. Those outside
    # Sentry:: tell so themselves, once loaded: unless they cannot be (e.g.
    # without Mojolicious), their frames are on no stack.
    it 'knows every package of the SDK as such' => sub {
      my $lib =
        $INC{'Sentry/Internal/Stacktrace.pm'} =~
        s{Sentry/Internal/Stacktrace\.pm\z}{}r;
      my %module_of;
      File::Find::find(
        {
          no_chdir => 1,
          wanted => sub {
            return if !/\.pm\z/;
            my $module = File::Spec->abs2rel($_, $lib);
            open my $fh, '<', $_ or die "$_: $!";
            $module_of{$_} = $module
              for map { /\Apackage\s+([\w:]+)/ } readline $fh;
          },
        },
        $lib,
      );
      my %unloadable = map { ($_ => 1) }
        grep {
          !m{\ASentry/} &&
            !eval {
              require $_;
              1;
            }
        }
        values %module_of;
      delete @module_of{grep { $unloadable{$module_of{$_}} } keys %module_of};
      note "Not loadable here: $_" for sort keys %unloadable;
      my @inside = grep { m{\ASentry/} } values %module_of;
      local @INC{@inside} = map { "$lib$_" } @inside;

      is_deeply
        [
          grep {
            !Sentry::Internal::Stacktrace->is_sdk_package($_)
          } sort keys %module_of,
        ],
        [];
    };

    it 'registers frame filters by the kind of code' => sub {
      Sentry::Internal::Stacktrace->register_frame_filter(
        'My::Catching',
        kind => Sentry::Internal::Stacktrace::HELPER_CODE,
        catches => 1,
      );
      Sentry::Internal::Stacktrace->register_frame_filter(
        'My::Dying',
        kind => Sentry::Internal::Stacktrace::HELPER_CODE,
        dies => 1,
      );
      my %roles = map {
        my $package = $_;
        (
          $package => [
            map { Sentry::Internal::Stacktrace->$_($package) } qw(
              is_sdk_package is_helper_package is_catching_package
              is_dying_package
            ),
          ],
        );
      } qw(My::Plugin My::Helper My::Catching My::Dying My::App);
      is_deeply \%roles, {
        'My::Plugin' => [!!1, !!0, !!0, !!0],
        'My::Helper' => [!!1, !!1, !!0, !!0],
        'My::Catching' => [!!1, !!1, !!1, !!0],
        'My::Dying' => [!!1, !!1, !!0, !!1],
        'My::App' => [!!0, !!0, !!0, !!0],
      };
    };

    it 'knows the helpers of Perl and its ecosystem' => sub {
      my %roles = map {
        my $package = $_;
        (
          $package => [
            map { Sentry::Internal::Stacktrace->$_($package) } qw(
              is_helper_package is_catching_package is_dying_package
            ),
          ],
        );
      } qw(Carp CGI::Carp Try::Tiny Class::MOP);
      is_deeply \%roles, {
        Carp => [!!1, !!0, !!1],
        'CGI::Carp' => [!!1, !!0, !!1],
        'Try::Tiny' => [!!1, !!1, !!0],
        'Class::MOP' => [!!1, !!0, !!0],
      };
    };

    # Registered with the file they were loaded from
    it 'leaves out the frames in files of the SDK outside Sentry::' => sub {
      require Sentry::Internal::Plack::Body;
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::Error::throw'],
          ['My::App', $INC{'Sentry/Internal/Plack/Body.pm'}, 4, 'My::App::go'],
          ['main', '/app/script', 5, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace), [
        [undef, 5, undef],
        ['My::App', 3, 'My::App::go'],
      ];
    };

    it 'checks frame filters when registered' => sub {
      my @errors = map {
        my @arguments = $_->@*;
        eval {
          Sentry::Internal::Stacktrace->register_frame_filter(@arguments);
          1;
        };
        $@ =~ s/ at .*//sr;
      } ['My::X'],
        ['My::X', kind => 'app'],
        ['My::X', kind => Sentry::Internal::Stacktrace::HELPER_CODE, typo => 1],
        [
          'My::X',
          kind => Sentry::Internal::Stacktrace::HELPER_CODE,
          file => 'x.pm',
        ],
        [
          'My::X',
          kind => Sentry::Internal::Stacktrace::SDK_CODE,
          layer => 'call',
        ],
        [
          'My::X',
          kind => Sentry::Internal::Stacktrace::HELPER_CODE,
          layer => ['call'],
        ];
      is_deeply \@errors, [
        'Unknown kind of code: none',
        'Unknown kind of code: app',
        'Unknown arguments of register_frame_filter: typo',
        'Only code of the SDK has a file to filter',
        'The layer of a package is a list of its subroutines',
        'Only code of the SDK is a layer',
      ];
    };

    it 'classifies frames by their origin' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(
        origin => Sentry::Internal::Stacktrace::Origin->new(
          project_root => '/app',
          library_dirs => ['/perl/lib'],
        ),
        caller_frames => [
          ['JSON::PP', '/perl/lib/JSON/PP.pm', 1, 'JSON::PP::decode'],
          ['My::App', '/app/lib/My/App.pm', 2, 'JSON::PP::decode'],
        ],
      );

      is_deeply
        [
          map {
            [$_->filename, $_->abs_path, !!$_->in_app]
          } $stacktrace->frames->@*,
        ],
        [
          ['lib/My/App.pm', '/app/lib/My/App.pm', !!1],
          ['JSON/PP.pm', '/perl/lib/JSON/PP.pm', !!0],
        ];
    };
  };

  # Frames in caller() layout, innermost first: package, file, line, called
  # subroutine
  describe 'visible_frames()' => sub {
    before all => sub {
      Sentry::Internal::Stacktrace->register_frame_filter(
        'My::Layer',
        kind => Sentry::Internal::Stacktrace::SDK_CODE,
        file => '/sdk/My/Layer.pm',
        layer => ['call'],
      );
    };

    my $visible = sub (@frames) {
      my $next = Sentry::Internal::Stacktrace->visible_frames(sub ($i) {
        $frames[$i];
      });
      my @visible;
      while (my @indexes = $next->()) {
        push @visible, \@indexes;
      }
      return \@visible;
    };

    my $wrapper_file = $INC{'Sentry/Instrumentation/Patcher.pm'};

    # E.g. a callback of an event loop the SDK bound to the scopes
    it 'folds the SDK\'s calls into the call that entered the SDK' => sub {
      is_deeply
        $visible->(
          ['My::App', 'app.pl', 1, 'My::App::inner'],
          ['Sentry::Internal::Guard', 'g.pm', 2, 'My::App::callback'],
          ['Sentry::Scope', 's.pm', 3, 'Sentry::Internal::Guard::call'],
          [
            'My::Loop',
            'My/Loop.pm',
            4,
            'Sentry::Internal::Integration::X::__ANON__',
          ],
          ['main', 'app.pl', 5, 'My::Loop::run'],
        ),
        [[0, 0], [3, 1], [4, 4]];
    };

    it 'folds each run of the SDK\'s calls' => sub {
      is_deeply
        $visible->(
          ['Sentry::Internal::Guard', 'g.pm', 1, 'My::App::inner'],
          [
            'My::App',
            'app.pl',
            2,
            'Sentry::Internal::Integration::X::__ANON__',
          ],
          ['Sentry::Scope', 's.pm', 3, 'My::App::outer'],
          ['main', 'app.pl', 4, 'Sentry::Internal::Integration::Y::__ANON__'],
        ),
        [[1, 0], [3, 2]];
    };

    # Without the SDK there is no call of its API to show instead
    it 'keeps the SDK\'s calls of a callback given to its API' => sub {
      is_deeply
        $visible->(
          ['My::App', 'app.pl', 1, 'My::App::inner'],
          ['Sentry::Internal::Guard', 'g.pm', 2, 'My::App::callback'],
          ['Sentry::Scope', 's.pm', 3, 'Sentry::Internal::Guard::call'],
          ['My::App', 'app.pl', 4, 'Sentry::Scope::with_scope'],
          ['main', 'app.pl', 5, 'My::App::run'],
        ),
        [[0, 0], [1, 1], [2, 2], [3, 3], [4, 4]];
    };

    # Compiled in the package they wrap, named after it
    it 'knows the wrappers in other packages by their file' => sub {
      is_deeply
        $visible->(
          ['CGI::Application', 'App.pm', 1, 'My::App::hello'],
          [
            'Sentry::Instrumentation::Patcher',
            $wrapper_file,
            2,
            'CGI::Application::run',
          ],
          [
            'CGI::Application',
            $wrapper_file,
            3,
            'Sentry::Instrumentation::Patcher::__ANON__',
          ],
          ['main', 'app.pl', 4, 'CGI::Application::__ANON__'],
        ),
        [[0, 0], [3, 1]];
    };

    it 'leaves out the framework\'s glue calling a layer' => sub {
      is_deeply
        $visible->(
          ['My::Layer', '/sdk/My/Layer.pm', 1, 'My::App::handler'],
          ['Plack::Component', 'Component.pm', 2, 'My::Layer::call'],
          ['main', 'app.pl', 3, 'Plack::Component::__ANON__'],
        ),
        [[2, 0]];
    };

    # Also in Sentry's stack traces, which recorded the stack unfolded
    it 'leaves the framework\'s glue out of Sentry\'s frames' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(caller_frames => [
        ['My::Layer', '/sdk/My/Layer.pm', 1, 'My::App::handler'],
        ['Plack::Component', '/lib/Plack/Component.pm', 2, 'My::Layer::call'],
        ['main', '/app/app.pl', 3, 'Plack::Component::__ANON__'],
        ['main', '/app/app.pl', 4, 'main::serve'],
      ]);

      is_deeply summary($stacktrace), [
        [undef, 4, undef],
        [undef, 3, 'main::serve'],
      ];
    };

    # A handler the SDK calls from the statement C code died in, as perl
    # does without the SDK (see Sentry::Instrumentation::Patcher)
    my $relay = 'Sentry::Instrumentation::Patcher::__RELAY__';
    my @relayed = (
      ['My::App', 'app.pl', 1, 'My::App::handler'],
      ['Sentry::Instrumentation::Patcher', $wrapper_file, 2, $relay],
      [
        'My::Lib',
        $wrapper_file,
        3,
        'Sentry::Instrumentation::Patcher::__ANON__',
      ],
      ['My::App', 'app.pl', 1, 'My::Lib::query'],
      ['main', 'app.pl', 4, 'My::App::run'],
    );

    it 'folds the call of a relay into the statement it names' => sub {
      is_deeply $visible->(@relayed), [[3, 0], [4, 4]];
    };

    it 'leaves the call of a relay out of Sentry\'s frames' => sub {
      my $stacktrace = Sentry::Internal::Stacktrace->new(caller_frames => [
        map { [$_->@*] } @relayed,
      ]);

      is_deeply summary($stacktrace), [
        [undef, 4, undef],
        ['My::App', 1, 'My::App::run'],
      ];
    };

    it 'knows only the subroutines of a layer the framework calls' => sub {
      is_deeply
        $visible->(
          ['My::App', 'app.pl', 1, 'My::Layer::__ANON__'],
          ['main', 'app.pl', 2, 'My::App::run'],
        ),
        [[0, 0], [1, 1]];
    };

    it 'keeps the application\'s calls of the SDK' => sub {
      is_deeply
        $visible->(
          ['My::App', 'app.pl', 1, 'Sentry::SDK::capture_message'],
          ['main', 'app.pl', 2, 'My::App::run'],
        ),
        [[0, 0], [1, 1]];
    };

    it 'keeps calls of the SDK without an outer frame' => sub {
      is_deeply
        $visible->(
          ['My::App', 'app.pl', 1, 'My::App::inner'],
          ['Sentry::Internal::AtExit', 'a.pm', 2, 'My::App::at_exit'],
          [
            'Sentry::Internal::AtExit',
            'a.pm',
            3,
            'Sentry::Internal::AtExit::run',
          ],
        ),
        [[0, 0], [1, 1], [2, 2]];
    };

    it 'keeps code of the application named like the SDK' => sub {
      is_deeply
        $visible->(
          ['Sentry::Mine', '/app/lib/Sentry/Mine.pm', 1, 'Sentry::Mine::x'],
          ['main', 'app.pl', 2, 'Sentry::Mine::y'],
        ),
        [[0, 0], [1, 1]];
    };
  };

  describe 'frames of templates' => sub {
    my $template_frame = sub ($file, $line) {
      my @warnings;
      local $SIG{__WARN__} = sub { push @warnings, @_ };
      my $frame =
        Sentry::Internal::Stacktrace->new(origin => $origin, caller_frames => [
          [$file->name, $file, $line, ''],
          ['My::View', '/app/lib/My/View.pm', 9, ''],
        ])->frames->[-1];
      return [decode_json(encode_json($frame)), \@warnings];
    };

    it 'name the template, and have the source of its file' => sub {
      my $dir = tempdir(CLEANUP => 1);
      mkdir "$dir/shop";
      open my $fh, '>', "$dir/shop/index.tt" or die $!;
      print {$fh} "a\nb\nc\n";
      close $fh or die $!;
      $origin = Sentry::Internal::Stacktrace::Origin->new(project_root => $dir);

      is_deeply
        $template_frame->(
          Sentry::Internal::Stacktrace::TemplateFile->new(
            name => 'shop/index.tt',
            path => "$dir/shop/index.tt",
          ),
          2,
        ),
        [
          {
            in_app => json_true,
            abs_path => "$dir/shop/index.tt",
            filename => 'shop/index.tt',
            lineno => 2,
            module => 'shop/index.tt',
            pre_context => ['a'],
            context_line => 'b',
            post_context => ['c'],
          },
          [],
        ];
    };

    # Not a file of the working directory named like it
    it 'have no file and no line where unknown' => sub {
      my $dir = tempdir(CLEANUP => 1);
      open my $fh, '>', "$dir/index.tmpl" or die $!;
      print {$fh} "a\n";
      close $fh or die $!;
      my $cwd = getcwd;
      chdir $dir or die $!;
      my @frames = map {
        $template_frame->(
          Sentry::Internal::Stacktrace::TemplateFile->new(name => 'index.tmpl'),
          $_,
        )
      } 1, undef;
      chdir $cwd or die $!;

      is_deeply \@frames, [
        [
          {
            in_app => json_true,
            filename => 'index.tmpl',
            module => 'index.tmpl',
            lineno => 1,
          },
          [],
        ],
        [
          {
            in_app => json_true,
            filename => 'index.tmpl',
            module => 'index.tmpl',
          },
          [],
        ],
      ];
    };
  };

  # Templates are application code, wherever the application keeps them
  # (e.g. a template root shared by several checkouts), but those shipped in
  # a library; in_app_include/in_app_exclude decide first
  describe 'frames of templates in the application' => sub {
    my $in_app = sub (%origin) {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => '/app',
        library_dirs => ['/app/local/lib/perl5'],
        %origin,
      );
      return [
        map {
          my $file = Sentry::Internal::Stacktrace::TemplateFile->new($_->%*);
          !!Sentry::Internal::Stacktrace->new(
            origin => $origin,
            caller_frames => [[$file->name, $file, 1, '']],
          )->frames->[0]->in_app;
        } { name => 'shop/index.tt', path => '/app/templates/shop/index.tt' },
          {
            name => 'mojo/debug.html.ep',
            path =>
              '/app/local/lib/perl5/Mojolicious/resources/templates/' .
              'mojo/debug.html.ep',
          },
          { name => 'mail.tt', path => '/srv/shared/mail.tt' },
          { name => 'index.tmpl' },
      ];
    };

    it 'are application code unless in a library directory' => sub {
      is_deeply $in_app->(), [!!1, !!0, !!1, !!1];
    };

    it 'follow in_app_include and in_app_exclude by template name' => sub {
      is_deeply
        $in_app->(in_app_include => ['mojo/debug.html.ep'], in_app_exclude => [
          'shop/index.tt',
        ]),
        [!!0, !!1, !!1, !!1];
    };
  };

  # Code of a string eval has no file: its frames are as much the
  # application's as the code that compiled it, and have no source lines
  describe 'frames of eval strings' => sub {
    # HTTP::Tiny makes get and friends with one when it is loaded: the eval
    # is no longer on the stack, the file of the package compiled it
    it 'are library code where a library made a subroutine with one' => sub {
      local $INC{'Lib/Http.pm'} = '/perl/lib/Lib/Http.pm';

      is_deeply
        payloads(
          ['Lib::Http', '(eval 7)', 2, 'Lib::Http::request'],
          ['main', '/app/script', 9, 'Lib::Http::get'],
        ),
        [
          { %$script, lineno => 9, in_app => json_true },
          {
            filename => '(eval)',
            abs_path => '(eval 7)',
            lineno => 2,
            module => 'Lib::Http',
            function => 'Lib::Http::get',
            in_app => json_false,
          },
        ];
    };

    # Moo's accessors are compiled into a package of Moo's own, made when
    # the class is loaded
    it 'belong to the package of their subroutine, else' => sub {
      local $INC{'Lib/Cursor.pm'} = '/perl/lib/Lib/Cursor.pm';

      is_deeply
        payloads(
          [
            'Method::Generate::Accessor::_Generated',
            '(eval 1383)',
            20,
            'Lib::Cursor::_build_result',
          ],
          ['main', '/app/script', 9, 'Lib::Cursor::result'],
        )->[1],
        {
          filename => '(eval)',
          abs_path => '(eval 1383)',
          lineno => 20,
          module => 'Method::Generate::Accessor::_Generated',
          function => 'Lib::Cursor::result',
          in_app => json_false,
        };
    };

    it 'belong to the code running the eval, if it is on the stack' => sub {
      is_deeply
        payloads(
          ['Lib::Tpl', '(eval 6)', 1, 'Lib::Tpl::helper'],
          ['Lib::Tpl', '/perl/lib/Lib/Tpl.pm', 30, '(eval)', 0, undef, 'x()'],
          ['main', '/app/script', 9, 'Lib::Tpl::render'],
          ['main', '(eval 5)', 1, 'main::render_page'],
          ['main', '/app/script', 4, '(eval)', 0, undef, 'render_page()'],
        ),
        [
          { %$script, lineno => 4, in_app => json_true },
          {
            filename => '(eval)',
            abs_path => '(eval 5)',
            lineno => 1,
            in_app => json_true,
          },
          {
            %$script,
            lineno => 9,
            function => 'main::render_page',
            in_app => json_true,
          },
          {
            filename => 'Lib/Tpl.pm',
            abs_path => '/perl/lib/Lib/Tpl.pm',
            %$no_source,
            lineno => 30,
            module => 'Lib::Tpl',
            function => 'Lib::Tpl::render',
            in_app => json_false,
          },
          {
            filename => '(eval)',
            abs_path => '(eval 6)',
            lineno => 1,
            module => 'Lib::Tpl',
            function => 'Lib::Tpl::render',
            in_app => json_false,
          },
        ];
    };

    # As perl names them with the debugger's flags ($^P & 0x100)
    it 'belong to the file in their name' => sub {
      is_deeply
        payloads(
          ['Lib::Gen', '(eval 8)[/perl/lib/Lib/Gen.pm:12]', 1, 'Lib::Gen::x'],
          ['main', '/app/script', 9, 'Lib::Gen::run'],
        ),
        [
          { %$script, lineno => 9, in_app => json_true },
          {
            filename => '(eval)[/perl/lib/Lib/Gen.pm:12]',
            abs_path => '(eval 8)[/perl/lib/Lib/Gen.pm:12]',
            lineno => 1,
            module => 'Lib::Gen',
            function => 'Lib::Gen::run',
            in_app => json_false,
          },
        ];
    };

    it 'are application code in packages of templates' => sub {
      local $INC{'Lib/Template/Doc.pm'} = '/perl/lib/Lib/Template/Doc.pm';
      Sentry::Internal::Stacktrace->register_template_package(
        'Lib::Template::Doc',
      );

      is_deeply
        payloads(
          ['Lib::Template::Doc', '(eval 3)', 7, 'Lib::Template::Doc::render'],
          ['main', '/app/script', 9, 'Lib::Template::Doc::process'],
        )->[1],
        {
          filename => '(eval)',
          abs_path => '(eval 3)',
          lineno => 7,
          module => 'Lib::Template::Doc',
          function => 'Lib::Template::Doc::process',
          in_app => json_true,
        };
    };

    # A file named like the eval in the working directory is not its source
    it 'have no source lines' => sub {
      my $cwd = getcwd();
      my $dir = tempdir(CLEANUP => 1);
      open my $handle, '>', "$dir/(eval 9)" or die $!;
      print {$handle} "line 1\nline 2\n";
      close $handle or die $!;
      chdir $dir or die $!;
      my $payloads_in_dir = eval {
        payloads(
          ['main', '(eval 9)', 1, 'main::x'],
          ['main', '/app/script', 4, '(eval)', 0, undef, 'x()'],
        );
      };
      chdir $cwd or die $!;

      is_deeply $payloads_in_dir->[1], {
        filename => '(eval)',
        abs_path => '(eval 9)',
        lineno => 1,
        in_app => json_true,
      };
    };
  };

  # Moose compiles accessors and constructors with Eval::Closure into a
  # package Eval::Closure::Sandbox_N, N counting the closures compiled so
  # far, naming the file after the declaration ("#line" directive)
  describe 'frames of generated code' => sub {
    it 'are placed at the declaration they were generated for' => sub {
      is_deeply
        payloads(
          [
            'Eval::Closure::Sandbox_157',
            'reader My::Shape::area (defined at /app/lib/My/Shape.pm line 7)',
            8,
            'My::Shape::_build_area',
          ],
          ['main', '/app/script', 9, 'My::Shape::area'],
        ),
        [
          { %$script, lineno => 9, in_app => json_true },
          {
            filename => 'lib/My/Shape.pm',
            abs_path => '/app/lib/My/Shape.pm',
            %$no_source,
            lineno => 7,
            module => 'My::Shape',
            function => 'My::Shape::area',
            in_app => json_true,
          },
        ];
    };

    it 'are library code where a library declared them' => sub {
      is_deeply
        payloads(
          [
            'Eval::Closure::Sandbox_9',
            'constructor Lib::Shape::new (defined at /perl/lib/Lib/Shape.pm line 30)',
            45,
            'Lib::Shape::BUILD',
          ],
          ['main', '/app/script', 9, 'Lib::Shape::new'],
        )->[1],
        {
          filename => 'Lib/Shape.pm',
          abs_path => '/perl/lib/Lib/Shape.pm',
          %$no_source,
          lineno => 30,
          module => 'Lib::Shape',
          function => 'Lib::Shape::new',
          in_app => json_false,
        };
    };

    it 'are of the class they were generated for, declared in a role' => sub {
      is_deeply
        payloads(
          [
            'Eval::Closure::Sandbox_3',
            'reader My::Shape::id (defined at /app/lib/My/Role.pm line 5)',
            8,
            'My::Role::_build_id',
          ],
          ['main', '/app/script', 9, 'My::Shape::id'],
        )->[1],
        {
          filename => 'lib/My/Role.pm',
          abs_path => '/app/lib/My/Role.pm',
          %$no_source,
          lineno => 5,
          module => 'My::Shape',
          function => 'My::Shape::id',
          in_app => json_true,
        };
    };

    # Not of the sandbox, which is no class: as code of main, by its file
    it 'have no module where no function names the class' => sub {
      is_deeply
        payloads([
          'Eval::Closure::Sandbox_3',
          'reader My::Shape::id (defined at /app/lib/My/Shape.pm line 5)',
          8,
          'My::Shape::_build_id',
        ]),
        [
          {
            filename => 'lib/My/Shape.pm',
            abs_path => '/app/lib/My/Shape.pm',
            %$no_source,
            lineno => 5,
            in_app => json_true,
          },
        ];
    };

    it 'of delegations are placed at the attribute' => sub {
      is_deeply
        payloads(
          [
            'Eval::Closure::Sandbox_12',
            'inline delegation in My::Shape for size->width (attribute declared in /app/lib/My/Shape.pm at line 4)',
            3,
            'My::Size::width',
          ],
          ['main', '/app/script', 9, 'My::Shape::width'],
        )->[1],
        {
          filename => 'lib/My/Shape.pm',
          abs_path => '/app/lib/My/Shape.pm',
          %$no_source,
          lineno => 4,
          module => 'My::Shape',
          function => 'My::Shape::width',
          in_app => json_true,
        };
    };

    # E.g. of a role applied to a role
    it 'name anonymous classes and roles without their number' => sub {
      is_deeply
        payloads(
          [
            'Moose::Meta::Role::__ANON__::SERIAL::4',
            '/app/lib/My/Role.pm',
            3,
            'My::Role::check',
          ],
          [
            'main',
            '/app/script',
            9,
            'Moose::Meta::Role::__ANON__::SERIAL::4::run',
          ],
        )->[1],
        {
          filename => 'lib/My/Role.pm',
          abs_path => '/app/lib/My/Role.pm',
          %$no_source,
          lineno => 3,
          module => 'Moose::Meta::Role::__ANON__::SERIAL',
          function => 'Moose::Meta::Role::__ANON__::SERIAL::run',
          in_app => json_true,
        };
    };

    # Type constraints, closures compiled without a description: code of
    # the library that compiled them
    it 'name their sandbox without the number' => sub {
      local $INC{'Eval/Closure.pm'} = '/perl/lib/Eval/Closure.pm';

      is_deeply
        payloads(
          ['Eval::Closure::Sandbox_42', '(eval 99)', 3, 'Lib::Type::check'],
          [
            'Lib::Type',
            '/perl/lib/Lib/Type.pm',
            20,
            'Eval::Closure::Sandbox_42::__ANON__',
          ],
          ['main', '/app/script', 9, 'Lib::Type::validate'],
        )->[2],
        {
          filename => '(eval)',
          abs_path => '(eval 99)',
          lineno => 3,
          module => 'Eval::Closure::Sandbox',
          function => 'Eval::Closure::Sandbox::__ANON__',
          in_app => json_false,
        };
    };

    # Its description is no file
    it 'of Type::Tiny are library code without source' => sub {
      local $INC{'Eval/TypeTiny.pm'} = '/perl/lib/Eval/TypeTiny.pm';

      is_deeply
        payloads(
          [
            'Eval::TypeTiny::Sandbox',
            "compiled check 'Int'",
            5,
            'Type::Tiny::_failed_check',
          ],
          ['main', '/app/script', 9, 'Eval::TypeTiny::Sandbox::__ANON__'],
        )->[1],
        {
          filename => "compiled check 'Int'",
          abs_path => "compiled check 'Int'",
          lineno => 5,
          module => 'Eval::TypeTiny::Sandbox',
          function => 'Eval::TypeTiny::Sandbox::__ANON__',
          in_app => json_false,
        };
    };
  };

  # The name is the SDK's: caller() and the application keep __ANON__
  describe 'name_anonymous_sub()' => sub {
    my $file = $INC{'Fixture/Stacktrace.pm'};
    before each => sub { Sentry::Internal::Process->reset_for_tests };

    # The function of a frame at the statement of the subroutine
    my $function = sub ($subroutine, $line = 22) {
      my $stacktrace = Sentry::Internal::Stacktrace->new(caller_frames => [
        ['Fixture::Stacktrace', $file, $line, 'main::inner'],
        ['main', 'app.pl', 1, $subroutine],
      ]);
      return $stacktrace->frames->[-1]->function;
    };

    it 'names anonymous subroutines in their package for frames' => sub {
      my $anonymous = Fixture::Stacktrace::anonymous();
      Sentry::Internal::Stacktrace->name_anonymous_sub(
        $anonymous,
        'GET /users/:id',
      );
      my $named = \&Fixture::Stacktrace::outer_sub;
      Sentry::Internal::Stacktrace->name_anonymous_sub($named, 'GET /');

      is_deeply
        [
          (map { Sub::Util::subname($_) } $anonymous, $named),
          $function->('Fixture::Stacktrace::__ANON__'),
          $function->('main::__ANON__'),
        ],
        [
          'Fixture::Stacktrace::__ANON__',
          'Fixture::Stacktrace::outer_sub',
          'Fixture::Stacktrace::GET /users/:id',
          'main::__ANON__',
        ];
    };

    it 'keeps the first name' => sub {
      my $anonymous = Fixture::Stacktrace::anonymous();
      Sentry::Internal::Stacktrace->name_anonymous_sub($anonymous, $_)
        for qw(a b);

      is $function->('Fixture::Stacktrace::__ANON__'), 'Fixture::Stacktrace::a';
    };

    # E.g. two routes with callbacks on one line
    it 'names no frame several subroutines could be in' => sub {
      my @anonymous = Fixture::Stacktrace::two_anonymous();
      Sentry::Internal::Stacktrace->name_anonymous_sub($anonymous[$_], "r$_")
        for 0, 1;

      is $function->('Fixture::Stacktrace::__ANON__', 27),
        'Fixture::Stacktrace::__ANON__';
    };

    # A closure of each request, e.g. run modes made in setup
    it 'names the closures of a subroutine once' => sub {
      Sentry::Internal::Stacktrace->name_anonymous_sub(
        Fixture::Stacktrace::anonymous(),
        $_,
      ) for qw(a b);

      is $function->('Fixture::Stacktrace::__ANON__'), 'Fixture::Stacktrace::a';
    };
  };

  describe 'from_caller()' => sub {
    it 'starts at the place the calling subroutine was called' => sub {
      my $innermost = Fixture::Stacktrace::outer_sub()->caller_frames->[0];

      is_deeply [$innermost->@[0 .. 3]],
        [
          'Fixture::Stacktrace',
          $INC{'Fixture/Stacktrace.pm'},
          10,
          'Fixture::Stacktrace::inner_sub',
        ];
    };
  };

  # caller() walks the stack from the top for each level: taking every
  # frame of a recursion tens of thousands deep took seconds. Only the
  # frames at both ends are taken, 1000 each.
  describe 'deep stacks' => sub {
    my ($taken, $all);
    before all => sub {
      deep(2999, sub {
        $taken = Sentry::Internal::Stacktrace->frames_from_caller;
        $all = all_frames();
      });
    };

    it 'take the frames at both ends' => sub {
      is_deeply $taken, [$all->@[0 .. 999], $all->@[-1000 .. -1]];
    };

    it 'give the same stack trace' => sub {
      my %stack = (origin => $origin, include_source_context => 0);
      my @payloads = map {
        Sentry::Internal::Stacktrace->new(
          %stack,
          caller_frames => $_,
        )->to_payload
      } $taken, $all;

      is_deeply $payloads[0], $payloads[1];
    };

    # The height of the eval catching it: one near either end
    it 'tell where the exception is caught' => sub {
      my @heights;
      for my $eval_depth (2990, 5) {
        deep(
          2999,
          sub {
            my ($taken, $all) = (
              Sentry::Internal::Stacktrace->frames_from_caller,
              all_frames(),
            );
            push @heights, [
              map { Sentry::Internal::Stacktrace->catching_height($_) }
                $taken,
                $all,
            ];
          },
          $eval_depth,
        );
      }

      is_deeply \@heights, [map { [$_->[0], $_->[0]] } @heights];
    };

    it 'are told rethrown further out' => sub {
      my $exception = "deep rethrow\n";
      my ($original, $rethrown);
      eval {
        deep(2999, sub {
          $original = Sentry::Internal::Stacktrace->frames_from_caller;
        });
      };
      $rethrown = Sentry::Internal::Stacktrace->frames_from_caller;
      Sentry::Internal::Stacktrace::Registry->record($exception, $_)
        for $original, $rethrown;

      is(
        Sentry::Internal::Stacktrace::Registry->frames_for($exception),
        $original,
      );
    };
  };
};

# Recurses $depth times, then runs $code; inside an eval at $eval_depth
sub deep($depth, $code, $eval_depth = -1) {
  no warnings 'recursion'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return $code->() if !$depth;
  return eval {
    deep($depth - 1, $code, $eval_depth);
    1;
  } if $depth == $eval_depth;
  return deep($depth - 1, $code, $eval_depth);
}

# Every frame of the caller, as frames_from_caller takes them
sub all_frames() {
  my ($level, @frames) = (1);
  while (my @caller = caller $level++) {
    push @frames, \@caller;
  }
  return \@frames;
}

runtests;
