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

use Config qw(%Config);
use Cwd    qw(getcwd);
use Sentry::Stacktrace::Origin;

describe 'Sentry::Stacktrace::Origin' => sub {
  my $origin;

  before each => sub {
    $origin = Sentry::Stacktrace::Origin->new(
      home         => '/app',
      library_dirs =>
        ['/perl/lib/5.40/darwin', '/perl/lib/5.40', '/app/local/lib/perl5'],
    );
  };

  describe 'is_in_app()' => sub {
    it 'tells application from library code by location' => sub {
      is_deeply [
        map { $origin->is_in_app('Any', $_) ? 1 : 0 } '/app/lib/My/App.pm',
        '/app/script/app',
        '/perl/lib/5.40/Carp.pm',
        '/perl/lib/5.40/darwin/Encode.pm',
        '/app/local/lib/perl5/Mojo/Base.pm',
        '/elsewhere/Foo.pm',
        '/application/Foo.pm',
        'lib/My/App.pm',
        '(eval 12)',
        'template index.html.ep'
        ],
        [1, 1, 0, 0, 0, 0, 0, 1, 1, 1];
    };

    it 'treats relative paths into a library directory as library code' =>
      sub {
        my $cwd = getcwd();
        $origin->library_dirs(["$cwd/local/lib/perl5"]);

        is $origin->is_in_app('Mojo::Base', 'local/lib/perl5/Mojo/Base.pm'), 0;
      };

    it 'overrides the location with in_app_include and in_app_exclude' =>
      sub {
        $origin->in_app_include(['My::Lib', 'Other']);
        $origin->in_app_exclude(['My',      'My::Lib::Vendored']);

        is_deeply [
          map { $origin->is_in_app($_->[0], $_->[1]) ? 1 : 0 }
          ['My::Lib',           '/perl/lib/5.40/My/Lib.pm'],
          ['My::Lib::Deep',     '/perl/lib/5.40/My/Lib/Deep.pm'],
          ['My::Lib::Vendored', '/perl/lib/5.40/My/Lib/Vendored.pm'],
          ['My::App',           '/app/lib/My/App.pm'],
          ['My::Library',       '/app/lib/My/Library.pm'],
          ['Mine',              '/app/lib/Mine.pm'],
          ['Otherwise',         '/perl/lib/5.40/Otherwise.pm'],
          [undef,               '/app/lib/Main.pm'],
        ],
        [1, 1, 1, 0, 0, 1, 0, 1];
      };
  };

  describe 'filename()' => sub {
    it 'names files relative to their home or library directory' => sub {
      is_deeply [
        map { $origin->filename($_) } '/app/lib/My/App.pm',
        '/perl/lib/5.40/Carp.pm',
        '/perl/lib/5.40/darwin/Encode.pm',
        '/app/local/lib/perl5/Mojo/Base.pm',
        '/elsewhere/Foo.pm',
        'lib/My/App.pm',
        '(eval 12)'
        ],
        [
          'lib/My/App.pm',     'Carp.pm',
          'Encode.pm',         'Mojo/Base.pm',
          '/elsewhere/Foo.pm', 'lib/My/App.pm',
          '(eval 12)'
        ];
    };

    it 'handles the root directory as home' => sub {
      $origin->home('/');
      is_deeply [map { $origin->filename($_) } '/srv/app.pl'], ['srv/app.pl'];
    };
  };

  describe 'detected library directories' => sub {
    my $library_dirs;

    before all => sub {
      local @INC = (@INC, '/carton/local/lib/perl5', '/srv/my-app/lib');
      $library_dirs = { map { ($_ => 1) }
          Sentry::Stacktrace::Origin::_detect_library_dirs() };
    };

    it 'contains the directories perl installs modules to' => sub {
      my @expected = grep { defined && length }
        @Config{qw(privlibexp archlibexp sitelibexp sitearchexp)};
      is_deeply [grep { !$library_dirs->{$_} } @expected], [];
    };

    it 'contains local::lib and Carton directories' => sub {
      ok $library_dirs->{'/carton/local/lib/perl5'};
    };

    it 'does not contain application lib directories' => sub {
      ok !$library_dirs->{'/srv/my-app/lib'};
    };
  };
};

runtests;
