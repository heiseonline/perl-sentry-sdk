# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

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
    $origin = Sentry::Stacktrace::Origin->new(home => '/app');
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

    it 'attributes code in eval blocks to the enclosing subroutine' => sub {
      my $stacktrace = Sentry::Stacktrace->new(
        origin        => $origin,
        caller_frames => [
          ['My::App', '/app/lib/My/App.pm', 3, 'My::App::inner'],
          ['My::App', '/app/lib/My/App.pm', 3, '(eval)'],
          ['main',    '/app/script',        9, 'My::App::run'],
        ],
      );

      is_deeply summary($stacktrace),
        [
          ['main',    9, undef],
          ['My::App', 3, 'My::App::run'],
          ['My::App', 3, 'My::App::run'],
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
          home         => '/app',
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

      is_deeply $innermost, ['main', __FILE__, $CALL_LINE, 'main::inner_sub'];
    };
  };
};

runtests;
