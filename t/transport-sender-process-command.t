use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Config qw(%Config);
use Cwd ();
use File::Spec ();
use Local::Mock qw(stub);
use File::Temp qw(tempdir);
use Sentry::Internal::Runtime;
use Sentry::Internal::Transport::SenderProcess::Command;

# How the sender process is started: the perl, its arguments and its
# environment
describe 'Sentry::Internal::Transport::SenderProcess::Command' => sub {
  my $loaded_in = Sentry::Internal::Runtime->load_directory;

  # Runs $code in another directory, as applications do after loading the SDK
  my $elsewhere = sub ($code) {
    chdir tempdir(CLEANUP => 1) or die "chdir: $!";
    my @result = eval { $code->() };
    my $error = $@;
    chdir $loaded_in or die "chdir: $!";
    die $error if $error;
    return @result;
  };

  describe 'argv' => sub {
    it 'passes @INC, relative entries as of the SDK\'s loading' => sub {
      local @INC = ('relative/lib', '/absolute/lib', sub {});
      my @command =
        $elsewhere->(sub {
          Sentry::Internal::Transport::SenderProcess::Command->argv(
            '/usr/bin/perl',
          );
        });

      is_deeply \@command, [
        '/usr/bin/perl',
        "-I$loaded_in/relative/lib",
        '-I/absolute/lib',
        '-MSentry::Internal::Transport::SenderProcess::Main',
        '-e',
        'Sentry::Internal::Transport::SenderProcess::Main->run(@ARGV)',
        $$,
      ];
    };

    # E.g. it was removed: nothing better than perl's own reading
    it 'keeps @INC relative without the SDK\'s directory' => sub {
      local @INC = ('relative/lib', '/absolute/lib');
      stub('Sentry::Internal::Runtime', 'load_directory', sub ($class) {
        undef;
      });

      is_deeply
        [
          (Sentry::Internal::Transport::SenderProcess::Command->argv(
            '/usr/bin/perl',
          ))[1, 2],
        ],
        ['-Irelative/lib', '-I/absolute/lib'];
    };

    # Taint mode is perl's to switch on, at its start
    it 'runs the sender under taint mode where the worker runs' => sub {
      my $lib = File::Spec->rel2abs('lib');
      open my $output,
        '-|',
        $^X,
        '-T',
        "-I$lib",
        (map { "-I$_" } grep { !ref } @INC),
        '-MSentry::Internal::Transport::SenderProcess::Command',
        '-e',
        'print join "\n", Sentry::Internal::Transport::SenderProcess::Command->argv("/usr/bin/perl")' or
        die "Cannot run perl: $!";
      my ($perl, $switch) = map {
        chomp;
        $_;
      } readline $output;

      is_deeply [$perl, $switch], ['/usr/bin/perl', '-T'];
    };
  };

  describe 'environment' => sub {
    # E.g. PERL5OPT=-MSentry::SDK::Auto would set up the whole SDK and its
    # integrations in the sender
    it 'leaves out PERL5OPT' => sub {
      local %ENV = (
        PATH => '/opt/bin:/usr/bin',
        PERL5LIB => '/opt/lib',
        PERL5OPT => '-MSentry::SDK::Auto',
        LANG => 'C',
      );

      is_deeply {
        Sentry::Internal::Transport::SenderProcess::Command->environment
      }, { PATH => '/opt/bin:/usr/bin', PERL5LIB => '/opt/lib', LANG => 'C' };
    };
  };

  describe 'perl' => sub {
    my $real_perl = Cwd::realpath($^X);
    my $bin = tempdir(CLEANUP => 1);
    symlink $real_perl, "$bin/perl" or die "symlink: $!";

    # Where perl leaves $^X to argv[0], it is the perl that runs, unlike
    # perlpath: where perl was to be installed
    it 'finds a relative $^X in PATH' => sub {
      local $^X = 'perl';
      local $ENV{PATH} = "relative:$bin:/usr/bin";

      is(
        Sentry::Internal::Transport::SenderProcess::Command->perl,
        "$bin/perl",
      );
    };

    it 'resolves a relative $^X as of the SDK\'s loading' => sub {
      local $^X = File::Spec->abs2rel("$bin/perl", $loaded_in);
      my ($perl) =
        $elsewhere->(sub {
          Sentry::Internal::Transport::SenderProcess::Command->perl;
        });

      is $perl, File::Spec->rel2abs($^X, $loaded_in);
    };

    it 'finds no directory named perl in PATH' => sub {
      my $dir = tempdir(CLEANUP => 1);
      mkdir "$dir/perl" or die "mkdir: $!";
      local $^X = 'perl';
      local $ENV{PATH} = "$dir:$bin";

      is(
        Sentry::Internal::Transport::SenderProcess::Command->perl,
        "$bin/perl",
      );
    };

    it 'falls back to perlpath' => sub {
      local $^X = 'perl';
      local $ENV{PATH} = '/nonexistent';

      is(
        Sentry::Internal::Transport::SenderProcess::Command->perl,
        $Config{perlpath},
      );
    };

    it 'takes no web server for perl' => sub {
      local $^X = '/usr/sbin/httpd';

      is(
        Sentry::Internal::Transport::SenderProcess::Command->perl,
        $Config{perlpath},
      );
    };
  };
};

runtests;
