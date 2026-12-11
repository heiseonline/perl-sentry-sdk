use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Find                ();
use File::Path                qw(make_path);
use File::Spec                ();
use File::Temp                ();
use Local::Capture            qw(debug_log_of stderr_of);
use Local::Git                qw(environment_without_git);
use Sentry::Internal::Logger  ();
use Sentry::Internal::Release ();
use Sentry::SDK               ();
use Sentry::Transport::Memory ();

my $COMMIT = 'a' x 40;
my $OTHER  = 'b' x 40;
my %GIT    = (
  '.git/HEAD'            => "ref: refs/heads/main\n",
  '.git/refs/heads/main' => "$COMMIT\n"
);

# A directory holding $files (path => content)
sub project (%files) {
  my $dir = File::Temp->newdir;
  for my $path (sort keys %files) {
    my $file = File::Spec->catfile($dir, split m{/}, $path);
    make_path((File::Spec->splitpath($file))[1]);
    open my $fh, '>', $file or die "$file: $!";
    print {$fh} $files{$path};
    close $fh or die "$file: $!";
  }
  return $dir;
}

sub detect ($dir) { Sentry::Internal::Release->detect($dir && "$dir") }

# The release of an init with $options, and what its debug output says of it
sub release_of_init (%options) {
  my $log = stderr_of {
    Sentry::SDK->init({
      transport => Sentry::Transport::Memory->new, debug => 1, %options });
  };
  Sentry::Internal::Logger::logger()->active_contexts([]);
  return (
    Sentry::SDK->get_client->get_options->release,
    [$log =~ /^\[Sentry::Release\] (.*)$/mg]
  );
}

# A new repository made by git
sub git_repository () {
  local %ENV = environment_without_git();
  my $dir = File::Temp->newdir;
  system("git init -q $dir") == 0 or die "git failed\n";
  return $dir;
}

# The files below $dir and their content
sub files_of ($dir) {
  my %files;
  File::Find::find(
    sub {
      return if !-f;
      open my $fh, '<:raw', $_ or die "$File::Find::name: $!";
      $files{$File::Find::name} = do { local $/; <$fh> };
    },
    $dir
  );
  return \%files;
}

describe 'Sentry::Internal::Release->detect' => sub {
  it 'reads the first line of REVISION' => sub {
    is detect(project(REVISION => "  v1.2-3 \nsecond line\n")), 'v1.2-3';
  };

  it 'reads the branch checked out' => sub {
    my %head = ('.git/HEAD' => "ref: refs/heads/main\n");
    is_deeply [
      detect(project(%head, '.git/refs/heads/main' => "$COMMIT\n")),
      detect(project(
        %head,
        '.git/packed-refs' => "# pack-refs with: peeled\n"
          . "$OTHER refs/heads/mainline\n$COMMIT refs/heads/main\n^$OTHER\n"
      )),
      detect(project(
        %head,
        '.git/refs/heads/main' => "$COMMIT\n",
        '.git/packed-refs'     => "$OTHER refs/heads/main\n"
      )),
      ],
      [$COMMIT, $COMMIT, $COMMIT];
  };

  it 'reads a detached HEAD, also of SHA-256 repositories' => sub {
    is_deeply [map { detect(project('.git/HEAD' => "$_\n")) } $COMMIT,
      'c' x 64],
      [$COMMIT, 'c' x 64];
  };

  it 'reads a worktree, its branch in the common directory' => sub {
    my $repo = project(
      '.git/refs/heads/feature'     => "$COMMIT\n",
      '.git/worktrees/wt/HEAD'      => "ref: refs/heads/feature\n",
      '.git/worktrees/wt/commondir' => "../..\n",
    );
    my $worktree = project('.git' => "gitdir: $repo/.git/worktrees/wt\n");

    is detect($worktree), $COMMIT;
  };

  it 'prefers REVISION to .git, and both to the environment' => sub {
    local $ENV{GITHUB_SHA} = $OTHER;

    is_deeply [
      detect(project(%GIT, REVISION => "deployed\n")),
      detect(project(%GIT)),
      detect(project()), detect(undef),
      ],
      ['deployed', $COMMIT, $OTHER, $OTHER];
  };

  it 'reads the commit of CI systems and platforms in order' => sub {
    my @variables
      = qw(CI_COMMIT_SHA GITHUB_SHA SOURCE_VERSION HEROKU_SLUG_COMMIT);
    my %commit = map { ($_ => sprintf '%040x', length) } @variables;
    my @found;
    for my $i (0 .. $#variables) {
      local @ENV{ @variables[$i .. $#variables] }
        = @commit{ @variables[$i .. $#variables] };
      push @found, detect(undef);
    }
    my $not_a_commit = do {
      local $ENV{SOURCE_VERSION}     = 'v2';
      local $ENV{HEROKU_SLUG_COMMIT} = $COMMIT;
      detect(undef);
    };

    is_deeply [\@found, $not_a_commit], [[@commit{@variables}], $COMMIT];
  };

  it 'finds none in a repository without commit, nor without anything' =>
    sub {
      is_deeply [
        detect(project('.git/HEAD' => "ref: refs/heads/main\n")),
        detect(project(REVISION    => " \n")),
        detect(undef), detect(''),
      ],
      [undef, undef, undef, undef];
    };

  it 'passes over what it cannot read or Sentry would not take, saying why' =>
    sub {
      my @projects = (
        project(%GIT, REVISION => "deploy/2\n"),
        project(%GIT, REVISION => ('x' x 201) . "\n"),
        project('.git/HEAD' => "not a commit\n"),
        project('.git/HEAD' => "ref: ../../etc/passwd\n"),
        project('.git'      => "nothing\n"),
        project(
          '.git/HEAD'                 => "ref: refs/heads/.invalid\n",
          '.git/reftable/tables.list' => ''
        ),
      );

      my @releases;
      my $log = debug_log_of {
        @releases = map { detect($_) } @projects
      };

      is_deeply [\@releases, [$log =~ /^\[Sentry::Release\] (.*?)(?::.*)?$/mg]],
      [
        [$COMMIT, $COMMIT, undef, undef, undef, undef],
        [
          ('No release from REVISION', "Release $COMMIT from .git") x 2,
          ('No release from .git') x 4
        ]
      ];
    };

  it 'passes over a REVISION it may not read' => sub {
    my $project = project(%GIT, REVISION => "deployed\n");
    chmod 0, "$project/REVISION";
    my $readable = -r "$project/REVISION";    # by root
    my $release  = detect($project);
    chmod 0644, "$project/REVISION";

    is $release, $readable ? 'deployed' : $COMMIT;
  };

  # A worker runs the code it loaded, whatever was deployed since
  it 'reads the files of a project root once per process' => sub {
    my $project = project(REVISION => "1\n");
    my $first   = detect($project);
    open my $fh, '>', "$project/REVISION" or die $!;
    print {$fh} "2\n";
    close $fh or die $!;

    is_deeply [$first, detect($project)], ['1', '1'];
  };

  # The test's git commands must not reach the repository of a GIT_DIR
  # the test runs under, e.g. that of `git rebase --exec prove`
  it 'reads what git wrote' => sub {
    return pass 'needs git' if system('git --version >/dev/null 2>&1');
    my $outer  = git_repository();
    my $before = files_of("$outer/.git");
    local $ENV{GIT_DIR} = "$outer/.git";

    my $repo = git_repository();
    my @commits;
    {
      local %ENV = environment_without_git();
      my $git
        = "git -C $repo -c user.name=Test -c user.email=test\@example.com";
      system("$git commit -q --allow-empty -m one"
          . " && $git worktree add -q -b other $repo/wt 2>/dev/null"
          . " && $git -C $repo/wt commit -q --allow-empty -m two"
          . " && $git pack-refs --all") == 0
        or die "git failed\n";
      @commits
        = map { chomp(my $id = `$git rev-parse $_`); $id } qw(HEAD other);
    }

    is_deeply [detect($repo), detect("$repo/wt"), files_of("$outer/.git")],
      [@commits, $before];
  };
};

describe 'Sentry::SDK->init' => sub {
  my $project = project(REVISION => "deployed\n");

  after each => sub { Sentry::SDK->init({ dsn => '' }) };

  it 'detects the release only if neither option nor variable sets it' =>
    sub {
      my @releases = (
        [release_of_init(project_root => "$project", release => 'given')],
        do {
          local $ENV{SENTRY_RELEASE} = 'from variable';
          [release_of_init(project_root => "$project")];
        },
        [release_of_init(project_root => "$project")],
      );

      is_deeply \@releases,
      [
        ['given',         []],
        ['from variable', []],
        ['deployed',      ['Release deployed from REVISION']]
      ];
    };

  it 'reads files in a project_root given only' => sub {
    my $cwd     = File::Spec->rel2abs('.');
    my @release = eval {
      chdir $project or die "$project: $!";
      release_of_init();
    };
    my $error = $@;
    chdir $cwd or die "$cwd: $!";
    die $error if $error;

    is_deeply \@release, [undef, []];
  };

  it 'detects nothing if the release is turned off with an empty one' => sub {
    is_deeply [release_of_init(project_root => "$project", release => '')],
      [undef, []];
  };

  it 'detects nothing under a test harness, unless asked to send' => sub {
    local $ENV{HARNESS_ACTIVE}       = 1;
    local $ENV{SENTRY_SEND_IN_TESTS} = '';

    is_deeply [
      [release_of_init(project_root => "$project")],
      [release_of_init(project_root => "$project", send_in_tests => 1)]
      ],
      [[undef, []], ['deployed', ['Release deployed from REVISION']]];
  };
};

runtests;
