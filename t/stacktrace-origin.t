use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Config qw(%Config);
use Cwd qw(getcwd realpath);
use File::Path qw(make_path);
use File::Spec ();
use File::Temp qw(tempdir);
use Sentry::Internal::Process ();
use Sentry::Internal::Stacktrace::Origin;

sub touch($file) {
  open my $fh, '>', $file or die "$file: $!";
  return;
}

describe 'Sentry::Internal::Stacktrace::Origin' => sub {
  my $origin;

  before each => sub {
    $origin = Sentry::Internal::Stacktrace::Origin->new(
      project_root => '/app',
      library_dirs => [
        '/perl/lib/5.40/darwin',
        '/perl/lib/5.40',
        '/app/local/lib/perl5',
      ],
    );
  };

  describe 'is_in_app()' => sub {
    it 'tells application from library code by location' => sub {
      is_deeply
        [
          map { !!$origin->is_in_app('Any', $_) }
            '/app/lib/My/App.pm',
            '/app/script/app',
            '/perl/lib/5.40/Carp.pm',
            '/perl/lib/5.40/darwin/Encode.pm',
            '/app/local/lib/perl5/Mojo/Base.pm',
            '/elsewhere/Foo.pm',
            '/application/Foo.pm',
            'lib/My/App.pm',
            '(eval 12)',
            'template index.html.ep',
        ],
        [map { !!$_ } 1, 1, 0, 0, 0, 0, 0, 1, 1, 1];
    };

    # mod_perl's embedded interpreter names its outermost frame -e
    it 'treats -e as application code only in a perl -e program' => sub {
      is_deeply
        [
          map {
            !!Sentry::Internal::Stacktrace::Origin->new(
              program => $_,
            )->is_in_app('main', '-e')
          } '-e', '/usr/sbin/apache2',
        ],
        [!!1, !!0];
    };

    it 'treats relative paths into a library directory as library code' => sub {
      my $cwd = getcwd();
      my $origin = Sentry::Internal::Stacktrace::Origin->new(library_dirs => [
        "$cwd/local/lib/perl5",
      ]);

      is $origin->is_in_app('Mojo::Base', 'local/lib/perl5/Mojo/Base.pm'), 0;
    };

    it 'overrides the location with in_app_include and in_app_exclude' => sub {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => '/app',
        library_dirs => [
          '/perl/lib/5.40/darwin',
          '/perl/lib/5.40',
          '/app/local/lib/perl5',
        ],
        in_app_include => ['My::Lib', 'Other'],
        in_app_exclude => ['My', 'My::Lib::Vendored'],
      );

      is_deeply
        [
          map { !!$origin->is_in_app($_->[0], $_->[1]) }
            ['My::Lib', '/perl/lib/5.40/My/Lib.pm'],
            ['My::Lib::Deep', '/perl/lib/5.40/My/Lib/Deep.pm'],
            ['My::Lib::Vendored', '/perl/lib/5.40/My/Lib/Vendored.pm'],
            ['My::App', '/app/lib/My/App.pm'],
            ['My::Library', '/app/lib/My/Library.pm'],
            ['Mine', '/app/lib/Mine.pm'],
            ['Otherwise', '/perl/lib/5.40/Otherwise.pm'],
            [undef, '/app/lib/Main.pm'],
        ],
        [map { !!$_ } 1, 1, 1, 0, 0, 1, 0, 1];
    };
  };

  describe 'filename()' => sub {
    it 'names files relative to the project root or library directory' => sub {
      is_deeply
        [
          map { $origin->filename($_) }
            '/app/lib/My/App.pm',
            '/perl/lib/5.40/Carp.pm',
            '/perl/lib/5.40/darwin/Encode.pm',
            '/app/local/lib/perl5/Mojo/Base.pm',
            '/elsewhere/Foo.pm',
            'lib/My/App.pm',
            '(eval 12)',
        ],
        [
          'lib/My/App.pm',
          'Carp.pm',
          'Encode.pm',
          'Mojo/Base.pm',
          '/elsewhere/Foo.pm',
          'lib/My/App.pm',
          '(eval 12)',
        ];
    };
  };

  # The working directory of many daemons; as in sentry-python, every file
  # outside the library directories is application code
  describe 'with the root directory as project root' => sub {
    it 'keeps absolute names' => sub {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => '/',
        library_dirs => ['/perl/lib/5.40'],
      );

      is_deeply
        [
          map { [$origin->filename($_), !!$origin->is_in_app('Any', $_)] }
            '/srv/app.pl',
            '/perl/lib/5.40/Carp.pm',
            'lib/My/App.pm',
        ],
        [['/srv/app.pl', !!1], ['Carp.pm', !!0], ['lib/My/App.pm', !!1]];
    };
  };

  # Perl names files by the path they were loaded by, the working
  # directory (the default project root) is a real path
  describe 'with a symbolic link to the application' => sub {
    my ($real, $link);

    before all => sub {
      my $dir = realpath(tempdir(CLEANUP => 1));
      ($real, $link) = ("$dir/releases/1", "$dir/current");
      make_path("$real/lib/My");
      make_path("$dir/releases/2", "$real/conf");
      touch("$real/app.pl");
      touch("$real/lib/My/App.pm");
      touch("$real/conf/Db.pm");
      symlink $real, $link or die "symlink: $!";
    };

    it 'names its files relative to the real project root' => sub {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => $real,
        library_dirs => [],
      );

      is_deeply
        [
          map { [$origin->filename($_), !!$origin->is_in_app('Any', $_)] }
            "$link/app.pl",
            "$real/lib/My/App.pm",
        ],
        [['app.pl', !!1], ['lib/My/App.pm', !!1]];
    };

    it 'names its files relative to the project root through it' => sub {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => $link,
        library_dirs => [],
      );

      is_deeply
        [
          map { [$origin->filename($_), !!$origin->is_in_app('Any', $_)] }
            "$link/app.pl",
            "$real/lib/My/App.pm",
        ],
        [['app.pl', !!1], ['lib/My/App.pm', !!1]];
    };

    it 'leaves out the source of files of source_context_exclude' => sub {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => $real,
        library_dirs => [],
      );

      is_deeply
        [
          map { !!$origin->is_at_or_below($_, 'conf') }
            "$link/conf/Db.pm",
            "$link/app.pl",
        ],
        [!!1, !!0];
    };

    # Deploys switch the link while processes run on (the last example: it
    # switches it)
    it 'resolves its directories once' => sub {
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => $real,
        library_dirs => [],
      );
      my $seen = [$origin->filename("$link/app.pl")];
      unlink $link or die "unlink: $!";
      symlink "$real/../2", $link or die "symlink: $!";
      push @$seen, $origin->filename("$link/other.pl");

      is_deeply $seen, ['app.pl', 'other.pl'];
    };
  };

  describe 'abs_path()' => sub {
    # Perl names the script ($0) and modules of relative @INC entries
    # relative to the directory it started in
    it 'makes relative names absolute, also after a chdir' => sub {
      my $start = getcwd();
      my $file = File::Spec->abs2rel(__FILE__);
      chdir File::Spec->rootdir or die "chdir: $!";
      my @paths =
        map { $origin->abs_path($_) } $file, '(eval 5)', '-e', '/app/script';
      chdir $start or die "chdir back: $!";

      is_deeply \@paths, [
        File::Spec->rel2abs($file),
        '(eval 5)',
        '-e',
        '/app/script',
      ];
    };
  };

  # What a file tells is remembered: it must follow the attributes
  describe 'remembered files' => sub {
    # Neither a setter nor a change in place: the answers stay true
    it 'follow from attributes that cannot change' => sub {
      my $dirs = ['/perl/lib/5.40'];
      my $origin = Sentry::Internal::Stacktrace::Origin->new(
        project_root => '/app',
        library_dirs => $dirs,
      );
      my $file = '/app/lib/My/App.pm';
      my @before = (
        $origin->filename($file),
        !!$origin->is_in_app('My', $file),
      );
      push $dirs->@*, '/app/lib';
      push $origin->library_dirs->@*, '/app/lib';
      my $set = eval {
        $origin->project_root('/elsewhere');
        1;
      };

      is_deeply
        [
          @before,
          $set,
          $origin->filename($file),
          !!$origin->is_in_app('My', $file),
          $origin->library_dirs,
        ],
        ['lib/My/App.pm', !!1, undef, 'lib/My/App.pm', !!1, ['/perl/lib/5.40']];
    };

    # Each string eval is a file of its own
    it 'are at most 1000' => sub {
      $origin->filename("(eval $_)") for 1 .. 2500;
      my $remembered = $origin->remembered_files;

      is_deeply [$remembered > 0, $remembered <= 1000], [!!1, !!1];
    };
  };

  describe 'detected library directories' => sub {
    my $library_dirs;

    before all => sub {
      local @INC = (@INC, '/carton/local/lib/perl5', '/srv/my-app/lib');
      Sentry::Internal::Process->reset_for_tests; # detected anew
      $library_dirs = {
        map {
          ($_ => 1)
        } Sentry::Internal::Stacktrace::Origin->new->library_dirs->@*,
      };
    };

    it 'contains the directories perl installs modules to' => sub {
      my @expected = grep { defined && length } @Config{qw(
        privlibexp archlibexp sitelibexp sitearchexp
      )};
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
