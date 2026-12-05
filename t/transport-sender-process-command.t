use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Config     qw(%Config);
use Cwd        ();
use File::Spec ();
use File::Temp qw(tempdir);
use Sentry::Runtime;
use Sentry::Transport::SenderProcess;

# How the sender process is started: the perl, its arguments and its
# environment
describe 'Sentry::Transport::SenderProcess' => sub {
  my $loaded_in = Sentry::Runtime->load_directory;

  # Runs $code in another directory, as applications do after loading the SDK
  my $elsewhere = sub ($code) {
    chdir tempdir(CLEANUP => 1) or die "chdir: $!";
    my @result = eval { $code->() };
    my $error  = $@;
    chdir $loaded_in or die "chdir: $!";
    die $error if $error;
    return @result;
  };

  describe '_command()' => sub {
    it 'passes @INC, relative entries as of the SDK\'s loading' => sub {
      local @INC = ('relative/lib', '/absolute/lib', sub { });
      my @command = $elsewhere->(
        sub { Sentry::Transport::SenderProcess::_command('/usr/bin/perl') });

      is_deeply \@command,
        [
          '/usr/bin/perl',
          "-I$loaded_in/relative/lib",
          '-I/absolute/lib',
          '-MSentry::Transport::SenderProcess::Main',
          '-e',
          'Sentry::Transport::SenderProcess::Main->run(@ARGV)',
          $$,
        ];
    };

    # E.g. it was removed: nothing better than perl's own reading
    it 'keeps @INC relative without the SDK\'s directory' => sub {
      local @INC = ('relative/lib', '/absolute/lib');
      no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      local *Sentry::Runtime::load_directory = sub ($class) {undef};

      is_deeply [
        (Sentry::Transport::SenderProcess::_command('/usr/bin/perl'))[1, 2]
      ], ['-Irelative/lib', '-I/absolute/lib'];
    };
  };

  describe '_perl()' => sub {
    my $real_perl = Cwd::realpath($^X);
    my $bin       = tempdir(CLEANUP => 1);
    symlink $real_perl, "$bin/perl" or die "symlink: $!";

    # Where perl leaves $^X to argv[0], it is the perl that runs, unlike
    # perlpath: where perl was to be installed
    it 'finds a relative $^X in PATH' => sub {
      local $^X = 'perl';
      local $ENV{PATH} = "relative:$bin:/usr/bin";

      is Sentry::Transport::SenderProcess::_perl(), "$bin/perl";
    };

    it 'resolves a relative $^X as of the SDK\'s loading' => sub {
      local $^X = File::Spec->abs2rel("$bin/perl", $loaded_in);
      my ($perl)
        = $elsewhere->(sub { Sentry::Transport::SenderProcess::_perl() });

      is $perl, File::Spec->rel2abs($^X, $loaded_in);
    };

    it 'finds no directory named perl in PATH' => sub {
      my $dir = tempdir(CLEANUP => 1);
      mkdir "$dir/perl" or die "mkdir: $!";
      local $^X = 'perl';
      local $ENV{PATH} = "$dir:$bin";

      is Sentry::Transport::SenderProcess::_perl(), "$bin/perl";
    };

    it 'falls back to perlpath' => sub {
      local $^X = 'perl';
      local $ENV{PATH} = '/nonexistent';

      is Sentry::Transport::SenderProcess::_perl(), $Config{perlpath};
    };

    it 'takes no web server for perl' => sub {
      local $^X = '/usr/sbin/httpd';

      is Sentry::Transport::SenderProcess::_perl(), $Config{perlpath};
    };
  };
};

runtests;
