use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Stacktrace;
use Sentry::Stacktrace::Origin;

sub summary ($stacktrace) {
  return [map { [$_->module, $_->line, $_->function] } $stacktrace->frames->@*];
}

my $CALL_LINE;

sub inner_sub { return Sentry::Stacktrace->from_caller }
sub outer_sub { $CALL_LINE = __LINE__; return inner_sub() }

describe 'Sentry::Stacktrace' => sub {
  my $origin;

  before each => sub {
    $origin = Sentry::Stacktrace::Origin->new(project_root => '/app');
  };

  describe 'frames' => sub {
    it 'names the subroutine containing each line, outermost first' => sub {

      # die in My::App::inner, called by My::App::outer, called by the script
      my $stacktrace = Sentry::Stacktrace->new(
        origin        => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3,  'Some::Handler::__ANON__'],
          ['My::App', '/app/lib/My/App.pm', 7,  'My::App::inner'],
          ['main',    '/app/script',        12, 'My::App::outer'],
        ],
      );

      is_deeply summary($stacktrace),
        [
          ['main',    12, undef],
          ['My::App', 7,  'My::App::outer'],
          ['My::App', 3,  'My::App::inner'],
        ];
    };

    # The frame of an eval block repeats the place of the eval
    it 'attributes code in eval blocks to the enclosing subroutine' => sub {
      my $stacktrace = Sentry::Stacktrace->new(
        origin        => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::App::inner'],
          ['My::App', '/app/lib/My/App.pm', 3, '(eval)', 0, undef, undef],
          ['main',    '/app/script',        9, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace),
        [['main', 9, undef], ['My::App', 3, 'My::App::run']];
    };

    it 'keeps the frames of eval strings' => sub {
      my $stacktrace = Sentry::Stacktrace->new(
        origin        => $origin,
        caller_frames => [
          ['My::App', '(eval 5)',           1, 'My::App::inner'],
          ['My::App', '/app/lib/My/App.pm', 3, '(eval)', 0, undef, 'inner()'],
          ['main',    '/app/script',        9, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace),
        [
          ['main',    9, undef],
          ['My::App', 3, 'My::App::run'],
          ['My::App', 1, 'My::App::run'],
        ];
    };

    it 'leaves out the frames of real eval blocks' => sub {
      my $line;
      my $stacktrace
        = eval { $line = __LINE__; Sentry::Stacktrace->from_caller };

      is_deeply [grep { $_->line == $line } $stacktrace->frames->@*], [];
    };

    # Plack::Util names it after the encoded path of the .psgi file
    it 'names the package of a .psgi file the same in every directory' =>
      sub {
        my $sandbox    = 'Plack::Sandbox::_2fsrv_2frelease_2d42_2fapp_2epsgi';
        my $stacktrace = Sentry::Stacktrace->new(
          origin        => $origin,
          caller_frames => [
            [$sandbox, '/srv/release-42/app.psgi', 3,   "${sandbox}::helper"],
            [$sandbox, '/srv/release-42/app.psgi', 9,   "${sandbox}::__ANON__"],
            ['Plack::Util', '/lib/Plack/Util.pm',  145, 'Plack::Util::run_app'],
          ],
        );

        is_deeply summary($stacktrace),
        [
          ['Plack::Util',    145, undef],
          ['Plack::Sandbox', 9,   'Plack::Util::run_app'],
          ['Plack::Sandbox', 3,   'Plack::Sandbox::__ANON__'],
        ];
      };

    # ModPerl::RegistryCooker names it after the handler class and the
    # encoded path of the script
    it 'names the package of a Registry script the same in every directory' =>
      sub {
        my $root       = 'ModPerl::ROOT::ModPerl::Registry';
        my $script     = "${root}::srv_release_2d42_htdocs_report_2epl";
        my $file       = '/srv/release-42/htdocs/report.pl';
        my $stacktrace = Sentry::Stacktrace->new(
          origin        => $origin,
          caller_frames => [
            [$script, $file, 3, "${script}::helper"],
            [$script, $file, 9, "${script}::handler"],
            [
              'ModPerl::RegistryCooker', '/lib/ModPerl/RegistryCooker.pm',
              204,                       'ModPerl::RegistryCooker::run'
            ],
          ],
        );

        is_deeply summary($stacktrace),
        [
          ['ModPerl::RegistryCooker', 204, undef],
          [$root,                     9,   'ModPerl::RegistryCooker::run'],
          [$root,                     3,   "${root}::handler"],
        ];
      };

    it 'leaves out frames of the SDK and of helpers' => sub {
      my $stacktrace = Sentry::Stacktrace->new(
        origin        => $origin,
        caller_frames => [
          ['Sentry::Client', '/sdk/Sentry/Client.pm', 1, 'Sentry::Client::x'],
          ['Try::Tiny',      '/lib/Try/Tiny.pm',      2, 'main::__ANON__'],
          ['My::App',        '/app/lib/My/App.pm',    3, 'Try::Tiny::try'],
          [
            'Mojolicious::Plugin::SentrySDK', '/sdk/SentrySDK.pm',
            4,                                'My::App::handler'
          ],
          ['main', '/app/script', 5, 'Mojolicious::Plugin::SentrySDK::x'],
        ],
      );

      is_deeply summary($stacktrace),
        [['main', 5, undef], ['My::App', 3, 'My::App::handler'],];
    };

    it 'classifies frames by their origin' => sub {
      my $stacktrace = Sentry::Stacktrace->new(
        origin => Sentry::Stacktrace::Origin->new(
          project_root => '/app',
          library_dirs => ['/perl/lib']
        ),
        caller_frames => [
          ['Carp',    '/perl/lib/Carp.pm',  1, 'Carp::croak'],
          ['My::App', '/app/lib/My/App.pm', 2, 'Carp::croak'],
        ],
      );

      is_deeply [map { [$_->filename, $_->abs_path, $_->in_app ? 1 : 0] }
          $stacktrace->frames->@*],
        [
          ['lib/My/App.pm', '/app/lib/My/App.pm', 1],
          ['Carp.pm',       '/perl/lib/Carp.pm',  0]
        ];
    };
  };

  describe 'from_caller()' => sub {
    it 'starts at the place the calling subroutine was called' => sub {
      my $innermost = outer_sub()->caller_frames->[0];

      is_deeply [$innermost->@[0 .. 3]],
        ['main', __FILE__, $CALL_LINE, 'main::inner_sub'];
    };
  };
};

runtests;
