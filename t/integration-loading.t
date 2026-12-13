use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use File::Basename qw(basename);
use JSON::PP ();
use Local::Capture qw(capture stderr_of);
use Local::Mock qw(stub stub_env);
use Sentry::Internal::Client::Integrations ();
use Sentry::Internal::Integration ();
use Sentry::Options ();

# Integrations are loaded once the application loads a module they
# instrument. Most examples run in a perl of their own: this test has
# loaded much.

use constant _PREAMBLE => <<~'PERL';
  use Sentry::Internal::Base;
  use JSON::PP ();
  use POSIX ();
  use Sentry::Instrumentation::Patcher ();
  use Sentry::SDK;
  use Sentry::Transport::Memory;
  $| = 1;
  sub init (%options) {
    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new, %options });
  }
  sub report ($data) { print JSON::PP->new->canonical->encode($data), "\n" }
  sub file_of ($module) { $module =~ s{::}{/}gr . '.pm' }
  sub integration_files () { [sort grep { m{^Sentry/Integration/} } keys %INC] }
  # Whether $class is loaded, patches $package::$method, and which instance
  # the client uses, with breadcrumbs and tracing only if turned off
  sub state_of ($class, $package, $method) {
    my $integration = Sentry::SDK->get_client->get_integration($class);
    my %args = $integration ? %$integration : ();
    delete @args{ grep { $args{$_} } qw(breadcrumbs tracing) };
    return {
      code     => $INC{ file_of($class) } ? 'loaded' : 'not loaded',
      wrapped  => Sentry::Instrumentation::Patcher::wrapped_method($package->can($method)),
      instance => $integration ? { class => ref $integration, %args } : undef,
    };
  }
  # The default integrations installed for the client although nothing
  # they instrument is loaded, and those missing although something is
  sub mismatches () {
    my $client = Sentry::SDK->get_client;
    return [
      grep { !$client->get_integration($_) != !Sentry::Internal::Integration->is_due($_) }
        Sentry::Internal::Integration->default_classes
    ];
  }
  PERL

# The program's report: one JSON line per report() call, and its stderr
sub run_perl($program, %options) {
  local @ENV{keys(($options{env} // {})->%*)} = values(
    ($options{env} // {})->%*
  );
  my ($stdout, $stderr) = capture {
    system $^X,
      ($options{lib} ? "-I$options{lib}" : ()),
      (map { "-I$_" } grep { !ref } @INC),
      ($options{module} // ()),
      '-e',
      _PREAMBLE . $program;
  };
  return {
    reports => [map { JSON::PP::decode_json($_) } split /\n/, $stdout],
    stderr => $stderr,
  };
}

my %INSTALLED_NET_FTP = (
  code => 'loaded',
  wrapped => 'Net::FTP::new',
  instance => { class => 'Sentry::Integration::NetFTP' },
);
my %WAITING_NET_FTP = (
  code => 'not loaded',
  wrapped => undef,
  instance => undef,
);

describe 'The default integrations' => sub {
  it 'are not loaded at init when nothing they instrument is' => sub {
    my $run = run_perl(<<~'PERL');
      init();
      report(integration_files());
      PERL

    is_deeply $run->{reports}, [
      [
        map { "Sentry/Integration/$_.pm" } qw(
          Base DieHandler HiddenFrames Modules Subprocess
        ),
      ],
    ];
  };

  # Applications compiled before their first request initializes (FastCGI
  # workers): backticks compile into calls of CORE::GLOBAL::readpipe only
  # if it exists already
  it 'that must be in place before the application compiles are loaded with the SDK' => sub {
    my $run = run_perl(<<~'PERL');
    my $list = eval 'sub { `echo listed` }' or die $@;
    require Sentry::Test;
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    my $request = Sentry::SDK->start_span({ name => 'request' });
    $list->();
    $request->end;
    report([map { $_->{attributes}{'sentry.origin'}{value} } $sentry->spans->@*]);
    PERL

    is_deeply $run->{reports}, [['auto.subprocess.readpipe', 'manual']];
  };

  it 'are loaded and installed once the application loads their module' => sub {
    my $run = run_perl(<<~'PERL');
      init();
      my $before = state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new');
      require Net::FTP;
      report([$before, state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new')]);
      PERL

    is_deeply $run->{reports}, [[{ %WAITING_NET_FTP }, { %INSTALLED_NET_FTP }]];
  };

  it 'are installed at init for modules loaded before' => sub {
    my $run = run_perl(<<~'PERL');
      require Net::FTP;
      init();
      report(state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new'));
      PERL

    is_deeply $run->{reports}, [{ %INSTALLED_NET_FTP }];
  };

  it 'stay unloaded when disabled' => sub {
    my $run = run_perl(<<~'PERL');
      init(disabled_integrations => ['Sentry::Integration::NetFTP']);
      require Net::FTP;
      report(state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new'));
      PERL

    is_deeply $run->{reports}, [{ %WAITING_NET_FTP }];
  };

  it 'give way to an instance of the same class in integrations' => sub {
    my $run = run_perl(<<~'PERL');
      require Sentry::Integration::NetFTP;
      init(integrations => [Sentry::Integration::NetFTP->new(breadcrumbs => 0)]);
      require Net::FTP;
      report(state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new'));
      PERL

    is_deeply $run->{reports}, [
      {
        %INSTALLED_NET_FTP,
        instance => {
          class => 'Sentry::Integration::NetFTP',
          breadcrumbs => 0,
        },
      },
    ];
  };

  # The clients of earlier inits may live on, but are not the SDK's anymore
  it 'follow the options of the latest init' => sub {
    my $run = run_perl(<<~'PERL');
      init();
      init(disabled_integrations => ['Sentry::Integration::NetFTP']);
      require Net::FTP;
      report(state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new'));
      init();
      report(state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new'));
      PERL

    is_deeply $run->{reports}, [{ %WAITING_NET_FTP }, { %INSTALLED_NET_FTP }];
  };

  # A preforking server initializes in the parent, a worker loads the
  # module
  it 'are installed in a forked child loading their module' => sub {
    my $run = run_perl(<<~'PERL');
      init();
      my $pid = fork // die "fork: $!";
      if (!$pid) {
        require Net::FTP;
        report({ child => state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new') });
        POSIX::_exit(0);
      }
      waitpid $pid, 0;
      report({ parent => state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new') });
      PERL

    is_deeply $run->{reports}, [
      { child => { %INSTALLED_NET_FTP } },
      { parent => { %WAITING_NET_FTP } },
    ];
  };

  it 'disable themselves for a module they do not fit, loaded after init' => sub {
    my $run = run_perl(
      <<~'PERL',
        init();
        require Net::FTP;
        report([
          Net::FTP->new->hello,
          state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new'),
          Sentry::Integration::NetFTP->is_disabled ? 'disabled' : 'enabled',
        ]);
        PERL
      lib => "$FindBin::RealBin/lib/fake-incompatible",
    );

    is_deeply
      [
        $run->{reports},
        $run->{stderr} =~ s/(missing methods: Net::FTP::)\w+/${1}.../r,
      ],
      [
        [
          [
            'hello',
            {
              code => 'loaded',
              wrapped => 'Net::FTP::new',
              instance => { class => 'Sentry::Integration::NetFTP' },
            },
            'disabled',
          ],
        ],
        '[Sentry] WARNING: Sentry::Integration::NetFTP disabled: missing' .
          " methods: Net::FTP::...\n",
      ];
  };

  it 'install what a module loads along, also loaded after init' => sub {
    my $run = run_perl(<<~'PERL');
      init();
      require Net::SMTP;
      require IPC::Cmd;
      report(mismatches());
      PERL

    is_deeply $run->{reports}, [[]];
  };

  # Each loads the other's modules while it compiles: Mojo::IOLoop and
  # Mojo::Promise, DBIx::Class and DBI
  my %together = (
    Mojolicious => [
      'Mojo::UserAgent',
      [qw(Mojo::IOLoop timer)],
      [qw(Mojo::Promise then)],
      [qw(Mojo::UserAgent start)],
    ],
    'DBIx::Class' => [
      # DBIx::Class loads DBI when it connects
      'DBIx::Class::Storage::DBI; require DBI',
      [qw(DBI connect)],
      [qw(DBIx::Class::Storage txn_do)],
    ],
  );
  for my $distribution (sort keys %together) {
    my ($module, @methods) = $together{$distribution}->@*;
    my $methods = join ', ', map { "[qw(@$_)]" } @methods;

    it "that depend on each other are installed together: $distribution" => sub {
      return pass "$distribution is not installed"
        if !eval "require $distribution; 1";
      my $run = run_perl(<<~"PERL");
        init();
        require $module;
        report([
          mismatches(),
          [map { Sentry::Instrumentation::Patcher::wrapped_method(\$_->[0]->can(\$_->[1])) } $methods],
          [grep { \$_->can('is_disabled') && \$_->is_disabled } Sentry::Internal::Integration->default_classes],
        ]);
        PERL

      is_deeply [$run->{reports}, $run->{stderr}],
        [[[[], [map { join '::', @$_ } @methods], []]], ''];
    };
  }

  # A directory put in front of the hook after init: a root span catches up
  it 'are installed for a module loaded past the hook' => sub {
    my $run = run_perl(<<~'PERL', env => {
    init();
    unshift @INC, $ENV{SENTRY_TEST_LIB};
    require Net::FTP;
    my $before = state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new');
    Sentry::SDK->start_span({ name => 'job' })->end;
    report([$before->{code}, state_of('Sentry::Integration::NetFTP', 'Net::FTP', 'new')->{code}]);
    PERL
      SENTRY_TEST_LIB => "$FindBin::RealBin/lib/fake-incompatible",
    });

    is_deeply $run->{reports}, [['not loaded', 'loaded']];
  };

  # Applications initialize per request (CGI::Application under FastCGI)
  it 'forget the clients of earlier inits waiting for their module' => sub {
    my $run = run_perl(<<~'PERL');
      init() for 1 .. 20;
      report(Sentry::Internal::Integration->waiting_clients('Sentry::Integration::NetFTP'));
      PERL

    is_deeply $run->{reports}, [1];
  };

  it 'are loaded alike with Sentry::SDK::Auto' => sub {
    my $run = run_perl(<<~'PERL', module => '-MSentry::SDK::Auto', env => {
    report([mismatches(), ref Sentry::SDK->get_client]);
    require Net::FTP;
    report([mismatches(), ref Sentry::SDK->get_client]);
    PERL
      SENTRY_DSN => 'https://key@127.0.0.1:9/1',
    });

    is_deeply $run->{reports}, [[[], 'Sentry::Client'], [[], 'Sentry::Client']];
  };

  it 'include the CGI one in a process started as CGI request' => sub {
    my @runs = map { run_perl(<<~'PERL', env => $_)->{reports} }
      init();
      report(integration_files());
      PERL
      { GATEWAY_INTERFACE => 'CGI/1.1', REQUEST_METHOD => 'GET' },
      {};

    is_deeply [map { [grep { m{/CGI\.pm\z} } $_->[0]->@*] } @runs],
      [['Sentry/Integration/CGI.pm'], []];
  };
};

describe 'Sentry::Internal::Client::Integrations' => sub {
  it 'has the mod_perl integration under mod_perl only' => sub {
    my @classes = map {
      stub_env(MOD_PERL => $_);
      [
        grep { $_ eq 'Sentry::Integration::ModPerl' }
          map { ref $_ }
          Sentry::Internal::Client::Integrations->from_options(
            Sentry::Options->new,
          )->all,
      ];
    } 'mod_perl/2.0.12', undef;

    is_deeply \@classes, [['Sentry::Integration::ModPerl'], []];
  };
};

describe 'Sentry::Internal::Integration' => sub {
  # E.g. a module it uses is not installed: the application goes on
  it 'tells why it cannot load an integration, logging it once' => sub {
    my @loaded;
    my $stderr = stderr_of {
      push @loaded, Sentry::Internal::Integration->load('My::Unloadable')
        for 1, 2;
    };

    is_deeply
      [
        (map { [$_->is_ok, $_->reason, $_->detail =~ /\A([^(]+)/] } @loaded),
        scalar(() = $stderr =~ /ERROR: Cannot load My::Unloadable: /g),
      ],
      [
        ([
          !!0,
          'cannot load',
          "My::Unloadable: Can't locate My/Unloadable.pm in \@INC ",
        ]) x 2,
        1,
      ];
  };

  # What loads an integration must be what it instruments: a module missing
  # would leave it unloaded
  it 'loads each default integration with the modules it patches' => sub {
    my (%patched, $class);
    stub('Sentry::Instrumentation::Patcher', 'when_loaded', sub ($module, $cb) {
      $patched{$class}{$module} = 1;
    });
    for (
      grep {
        Sentry::Internal::Integration->modules($_)
      } Sentry::Internal::Integration->default_classes,
    ) {
      $class = $_;
      Sentry::Internal::Integration->load($class);
      $class->new->setup_once;
    }

    is_deeply \%patched, {
      map {
        ($_ => { map { ($_ => 1) } Sentry::Internal::Integration->modules($_) })
      }
        grep { Sentry::Internal::Integration->modules($_) }
        Sentry::Internal::Integration->default_classes,
    };
  };

  it 'knows all integrations of the SDK' => sub {
    my %not_default =
      map { ($_ => 1) } qw(Base FunctionsToTrace Logging NetCmd TemplateFrames);
    my @files = map {
      basename($_, '.pm')
    } glob "$FindBin::RealBin/../lib/Sentry/Integration/*.pm";

    is_deeply
      [
        sort map { "Sentry::Integration::$_" }
          grep { !$not_default{$_} }
          @files,
      ],
      [sort(Sentry::Internal::Integration->default_classes)];
  };
};

runtests;
