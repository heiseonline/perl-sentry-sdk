use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Config     qw(%Config);
use Cwd        qw(getcwd);
use File::Spec ();
use Sentry::Internal::Stacktrace::Origin;

describe 'Sentry::Internal::Stacktrace::Origin' => sub {
  my $origin;

  before each => sub {
    $origin = Sentry::Internal::Stacktrace::Origin->new(
      project_root => '/app',
      library_dirs =>
        ['/perl/lib/5.40/darwin', '/perl/lib/5.40', '/app/local/lib/perl5'],
    );
  };

  describe 'is_in_app()' => sub {
    it 'tells application from library code by location' => sub {
      is_deeply [
        map { !!$origin->is_in_app('Any', $_) } '/app/lib/My/App.pm',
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
        [map { !!$_ } 1, 1, 0, 0, 0, 0, 0, 1, 1, 1];
    };

    # mod_perl's embedded interpreter names its outermost frame -e
    it 'treats -e as application code only in a perl -e program' => sub {
      is_deeply [
        map {
          !!Sentry::Internal::Stacktrace::Origin->new(program => $_)
            ->is_in_app('main', '-e')
        } '-e',
        '/usr/sbin/apache2'
        ],
        [!!1, !!0];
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
          map { !!$origin->is_in_app($_->[0], $_->[1]) }
          ['My::Lib',           '/perl/lib/5.40/My/Lib.pm'],
          ['My::Lib::Deep',     '/perl/lib/5.40/My/Lib/Deep.pm'],
          ['My::Lib::Vendored', '/perl/lib/5.40/My/Lib/Vendored.pm'],
          ['My::App',           '/app/lib/My/App.pm'],
          ['My::Library',       '/app/lib/My/Library.pm'],
          ['Mine',              '/app/lib/Mine.pm'],
          ['Otherwise',         '/perl/lib/5.40/Otherwise.pm'],
          [undef,               '/app/lib/Main.pm'],
        ],
        [map { !!$_ } 1, 1, 1, 0, 0, 1, 0, 1];
      };
  };

  describe 'filename()' => sub {
    it 'names files relative to the project root or library directory' =>
      sub {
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

    it 'handles the root directory as project root' => sub {
      $origin->project_root('/');
      is_deeply [map { $origin->filename($_) } '/srv/app.pl'], ['srv/app.pl'];
    };
  };

  describe 'abs_path()' => sub {

    # Perl names the script ($0) and modules of relative @INC entries
    # relative to the directory it started in
    it 'makes relative names absolute, also after a chdir' => sub {
      my $start = getcwd();
      my $file  = File::Spec->abs2rel(__FILE__);
      chdir File::Spec->rootdir or die "chdir: $!";
      my @paths = map { $origin->abs_path($_) } $file, '(eval 5)', '-e',
        '/app/script';
      chdir $start or die "chdir back: $!";

      is_deeply \@paths,
        [File::Spec->rel2abs($file), '(eval 5)', '-e', '/app/script'];
    };
  };

  # What a file tells is remembered: it must follow the attributes
  describe 'remembered files' => sub {
    it 'are told anew once an attribute they follow from is set' => sub {
      my $file   = '/app/lib/My/App.pm';
      my @before = (
        $origin->filename($file), !!$origin->is_in_app('My::App', $file),
        $origin->filename('-e'),  !!$origin->is_in_app('main',    '-e'),
      );
      $origin->project_root('/elsewhere');
      $origin->library_dirs(['/app/lib']);
      $origin->program('-e');

      is_deeply [
        @before,
        $origin->filename($file),
        !!$origin->is_in_app('My::App', $file),
        !!$origin->is_in_app('main',    '-e'),
        ],
        ['lib/My/App.pm', !!1, '-e', !!0, 'My/App.pm', !!0, !!1];
    };

    # Each string eval is a file of its own
    it 'are at most 1000' => sub {
      $origin->filename("(eval $_)") for 1 .. 2500;
      cmp_ok scalar keys $origin->{_files}->%*, '<=', 1000;
    };
  };

  describe 'detected library directories' => sub {
    my $library_dirs;

    before all => sub {
      local @INC = (@INC, '/carton/local/lib/perl5', '/srv/my-app/lib');
      $library_dirs = { map { ($_ => 1) }
          Sentry::Internal::Stacktrace::Origin::_detect_library_dirs() };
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
