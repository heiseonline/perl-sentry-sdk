use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(capture);
use IPC::Cmd ();
use IPC::Open2 qw(open2);
use Fixture::Subprocess ();
use IPC::Open3 qw(open3);
use Local::Recorded qw(attributes_of breadcrumbs sent_spans start_root_span);
use Local::Scopes qw(fresh_scopes);
use Sentry::Internal::Client::Cores ();
use Sentry::Client;
use Sentry::DataScrubber;
use Sentry::Integration::Subprocess qw(command_description);
use Sentry::Scope;
use Sentry::Test::Clock;
use Sentry::Transport::Memory;
use Sentry::Internal::SdkIo qw(as_sdk_io);

use constant EPOCH => 1_767_225_600; # 2026-01-01T00:00:00Z

my $integration;

my $init = sub (%options) {
  fresh_scopes();
  $integration = Sentry::Integration::Subprocess->new;
  Sentry::Scope->get_global_scope->set_client(
    Sentry::Client->new(options => {
      integrations => [$integration],
      traces_sample_rate => 1,
      transport => Sentry::Transport::Memory->new,
      %options,
    }),
  );
};
$init->();
Sentry::Integration::Subprocess->new->setup_once;

# A perl printing what its argument says
sub perl_command(@code) {
  return [$^X, '-e', join ';', @code];
}

sub shell_command($command) {
  return join ' ', map { "'$_'" } $command->@*;
}

# The spans of the root as [op, name, origin, attributes, status], in the
# order they ended
sub spans($root) {
  return [
    map {
      [
        $_->{attributes}{'sentry.op'},
        $_->{name},
        $_->{attributes}{'sentry.origin'},
        attributes_of($_),
        $_->{status},
      ]
    }
      grep { ($_->{parent_span_id} // '') eq $root->span_id }
      sent_spans()->@*,
  ];
}

sub in_root_span($code) {
  my $root = start_root_span();
  $code->();
  return $root;
}

describe 'Backticks' => sub {
  my $clock;

  before each => sub {
    $clock = Sentry::Test::Clock->freeze(EPOCH);
    $init->();
  };

  after each => sub { $clock->unfreeze };

  it 'are recorded as span until the command has ended' => sub {
    my $command = shell_command(perl_command('exit 3'));
    my $root = in_root_span(sub { my $output = `$command` });

    is_deeply spans($root), [
      [
        'subprocess',
        $command,
        'auto.subprocess.readpipe',
        { 'error.type' => '3' },
        'error',
      ],
    ];
  };

  it 'are recorded as breadcrumb, also without span' => sub {
    my $command = shell_command(perl_command('print 1'));
    my $output = qx{$command};

    is_deeply breadcrumbs(), [
      {
        timestamp => EPOCH,
        type => 'subprocess',
        category => 'subprocess',
        message => $command,
        data => { 'process.exit.code' => 0 },
      },
    ];
  };

  it 'give the command the trace of their span' => sub {
    my $command = shell_command(
      perl_command('print "$ENV{SENTRY_TRACE} $ENV{SENTRY_BAGGAGE}"'),
    );
    my $output;
    my $root = in_root_span(sub { $output = `$command` });

    my ($trace, $baggage) = split / /, $output;
    my ($span) = grep { !$_->{is_segment} } sent_spans()->@*;
    is_deeply
      [
        $trace,
        $baggage =~ /\bsentry-trace_id=([0-9a-f]{32})\b/,
        exists $ENV{SENTRY_TRACE},
      ],
      [join('-', $root->trace_id, $span->{span_id}, 1), $root->trace_id, !!0];
  };

  it 'keep context, return values and $?' => sub {
    my $command = shell_command(perl_command('print qq{a\nb\n}; exit 2'));
    my @list = `$command`;
    my $list = $?;
    my $scalar = readpipe $command;

    is_deeply [\@list, $list, $scalar, $?],
      [["a\n", "b\n"], 512, "a\nb\n", 512];
  };

  it 'are passed through without the integration' => sub {
    $init->(default_integrations => 0, integrations => []);
    my $command = shell_command(perl_command('print 1'));
    my $root = in_root_span(sub { my $output = `$command` });

    is_deeply [spans($root), breadcrumbs()], [[], []];
  };

  it "are left alone when run by the SDK's own I/O" => sub {
    my $command = shell_command(perl_command('print 1'));
    as_sdk_io(sub { my $output = `$command` });

    is_deeply breadcrumbs(), [];
  };
};

describe 'IPC::Open3' => sub {
  before each => sub { $init->() };

  it 'records starting the process, with its id' => sub {
    my ($pid, $output);
    my $root = in_root_span(sub {
      $pid = open3(my $in, my $out, undef, perl_command('print 1')->@*);
      $output = <$out>;
      waitpid $pid, 0;
    });

    is_deeply [$output, spans($root)],
      [
        1,
        [
          [
            'subprocess',
            join(' ', perl_command('print 1')->@*),
            'auto.subprocess.ipc_open3',
            { 'process.pid' => $pid },
            'ok',
          ],
        ],
      ];
  };

  it 'records open2 alike' => sub {
    my $root = in_root_span(sub {
      my $pid = open2(my $out, my $in, perl_command('print 1')->@*);
      waitpid $pid, 0;
    });

    is_deeply [map { $_->[2] } spans($root)->@*], ['auto.subprocess.ipc_open3'];
  };

  it "croaks at the application's call if the program cannot be run" => sub {
    my $error = eval {
      Fixture::Subprocess::open3_missing();
      1;
    }
      ? undef
      : $@;

    like $error,
      qr/\Aopen3: exec of \/nonexistent\/program failed: .* at \Q$INC{'Fixture\/Subprocess.pm'}\E line 11\.\n\z/;
  };
};

describe 'IPC::Cmd' => sub {
  before each => sub { $init->() };

  it 'records run until the command has ended, as one span' => sub {
    my $command = perl_command('exit 2');
    my @result;
    my $root = in_root_span(sub {
      @result = IPC::Cmd::run(command => $command);
    });

    is_deeply [!!$result[0], spans($root)],
      [
        !!0,
        [
          [
            'subprocess',
            join(' ', $command->@*),
            'auto.subprocess.ipc_cmd',
            { 'error.type' => '2' },
            'error',
          ],
        ],
      ];
  };
};

describe 'command_description()' => sub {
  my $scrubber = Sentry::DataScrubber->new;

  it 'filters credentials of lists and command lines' => sub {
    is_deeply
      [
        command_description($scrubber, [
          qw(curl --token abc -u me:pw --password=secret API_KEY=x -H),
          'Authorization: Bearer abc',
          '-H',
          'X-Identity-Hint: jane',
          'https://user:pw@example.com/a?api_key=1&page=2',
          ['sort', '--user=me:pw'],
        ]),
        command_description($scrubber, [
          q{mysql --password 'x y'  --host db PGPASSWORD=s run} .
            q{ 'http://u:p@example.org/' -H "Cookie: id=1" -u "me"},
        ]),
        command_description($scrubber, ['ls', undef]),
      ],
      [
        'curl --token [Filtered] -u me:[Filtered] --password=[Filtered]' .
          ' API_KEY=[Filtered] -H Authorization: [Filtered]' .
          ' -H X-Identity-Hint: [Filtered]' .
          ' https://example.com/a?api_key=[Filtered]&page=2' .
          ' sort --user=me:[Filtered]',
        'mysql --password [Filtered]  --host db PGPASSWORD=[Filtered] run' .
          q{ http://example.org/ -H Cookie: [Filtered] -u "me"},
        'ls ',
      ];
  };

  it 'filters cookies, not the value after a switch' => sub {
    is_deeply
      [
        command_description($scrubber, [qw(
          wget --keep-session-cookies --no-cookies https://example.com/x
        )]),
        command_description($scrubber, [qw(
          curl --cookie sso=abc -b sso=abc -b jar.txt https://example.com/
        )]),
      ],
      [
        'wget --keep-session-cookies --no-cookies https://example.com/x',
        'curl --cookie [Filtered] -b [Filtered] -b jar.txt https://example.com/',
      ];
  };
};

# The application must not notice the SDK: the same perl code, run with and
# without it, prints and warns the same and dies alike
describe 'With the SDK loaded first' => sub {
  my $sdk = join ' ',
    'BEGIN {',
    'require Sentry::SDK;',
    'require Sentry::Transport::Memory;',
    'Sentry::SDK->init({ transport => Sentry::Transport::Memory->new,',
    'traces_sample_rate => 1 });',
    'our $root = Sentry::SDK->start_span({ name => "test" }) }',
    'END { my $core = Sentry::Internal::Client::Cores->current;',
    '$core->send_buffered("span"); print STDERR "spans: ",',
    'join(",", map { $_->{attributes}{"sentry.origin"}{value} }',
    'grep { !$_->{is_segment} } $core->transport->spans->@*), "\n" }';

  # [stdout, stderr, exit code, origins of the spans]
  my $run = sub ($with_sdk, $code, %options) {
    my ($out, $err, $exit) = capture {
      system $^X,
        ($options{switches} // [])->@*,
        (map { "-I$_" } grep { !ref } @INC),
        '-e',
        join "\n",
          $options{before} // '',
          $with_sdk ? $sdk : '',
          '#line 1',
          $code;
      $? >> 8;
    };
    my ($spans) = $err =~ /^spans: (.*)$/m;
    $err =~ s/^spans: .*\n//m;
    return [$out, $err, $exit, $spans];
  };

  my $alike = sub ($code, $spans, %options) {
    my ($without, $with) = map { $run->($_, $code, %options) } !!0, !!1;
    is_deeply $with, [$without->@[0 .. 2], $spans];
  };

  it 'leaves context, $? and ${^CHILD_ERROR_NATIVE} as they were' => sub {
    $alike->(<<~'PERL', 'auto.subprocess.readpipe,auto.subprocess.readpipe');
      my @lines = `printf 'a\nb\n'`;
      print scalar(@lines), " $? ${^CHILD_ERROR_NATIVE}\n";
      my $output = `exit 3`;
      print "$? ${^CHILD_ERROR_NATIVE}\n";
      PERL
  };

  it 'leaves $! and the warning of a command that cannot run' => sub {
    $alike->(<<~'PERL', 'auto.subprocess.readpipe');
      use warnings;
      my $output = `/nonexistent/program`;
      print "$? ", 0+ $!, "\n";
      PERL
  };

  it 'decodes the output with the layers of the open pragma' => sub {
    $alike->(<<~'PERL', 'auto.subprocess.readpipe');
      use open IN => ':encoding(UTF-8)';
      my $output = `printf '\\303\\244'`;
      print length $output, "\n";
      PERL
  };

  it 'warns about an undefined command where it is run' => sub {
    $alike->(<<~'PERL', 'auto.subprocess.readpipe');
      use warnings;
      my $output = readpipe undef;
      PERL
  };

  it 'dies where the command is run under taint mode' => sub {
    $alike->(
      'my $output = `echo 1`; print "not reached\n"',
      'auto.subprocess.readpipe',
      switches => ['-T'],
    );
  };

  it 'calls an override of readpipe installed before, without warning' => sub {
    $alike->(
      'print `false`',
      'auto.subprocess.readpipe',
      before =>
        'BEGIN { no warnings "once";' .
        ' *CORE::GLOBAL::readpipe = sub { "mocked: $_[0]\n" } }',
    );
  };

  it 'is called by an override installed after it' => sub {
    my $output = $run->(!!1, <<~'PERL');
      BEGIN {
        my $sdk = \&CORE::GLOBAL::readpipe;
        no warnings 'redefine';
        *CORE::GLOBAL::readpipe = sub :prototype(_) { 'app: ' . $sdk->(@_) };
      }
      Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });
      print `echo 1`;
      PERL

    is_deeply $output, ["app: 1\n", '', 0, 'auto.subprocess.readpipe'];
  };

  it 'runs commands as without it during global destruction' => sub {
    $alike->(<<~'PERL', '');
      use warnings;
      our $object = bless {};
      sub DESTROY { print `echo destroyed` }
      PERL
  };

  it 'leaves $! as it was to the command' => sub {
    $alike->(<<~'PERL', 'auto.subprocess.readpipe');
      $! = 2;
      print `$^X -e 'print 0+\$!'`, "\n";
      PERL
  };

  it 'leaves the handles of open3 to the application' => sub {
    $alike->(<<~'PERL', 'auto.subprocess.ipc_open3');
      use IPC::Open3;
      my $pid = open3(my $in, my $out, undef, 'printf', 'hi');
      print scalar <$out>;
      waitpid $pid, 0;
      print " $?\n";
      PERL
  };
};

# Until a client uses the integration, the override is perl's readpipe
describe 'With the SDK loaded but not initialized' => sub {
  my $run = sub ($prelude, $code) {
    my ($out, $err, $exit) = capture {
      system $^X,
        (map { "-I$_" } grep { !ref } @INC),
        '-e',
        join "\n", $prelude, '#line 1', $code;
      $? >> 8;
    };
    return [$out, $err, $exit];
  };
  my $alike = sub ($code) {
    is_deeply $run->('BEGIN { require Sentry::SDK }', $code), $run->('', $code);
  };

  it 'leaves no frame of its own' => sub {
    is_deeply
      $run->(
        'BEGIN { no warnings "once";' .
          ' *CORE::GLOBAL::readpipe = sub { join " ", (caller)[1, 2] } }' .
          ' BEGIN { require Sentry::SDK }',
        'print `true`',
      ),
      ['-e 1', '', 0];
  };

  it 'leaves context, $?, warnings and the layers of the open pragma' => sub {
    $alike->(<<~'PERL');
        use warnings;
        use open IN => ':encoding(UTF-8)';
        my @lines = `printf 'a\nb\n'`;
        my $output = `printf '\\303\\244'`;
        print scalar(@lines), ' ', length $output, " $?\n";
        $output = `/nonexistent/program`;
        print "$? ", 0+ $!, "\n";
        $output = readpipe undef;
        PERL
  };

  it "leaves \$@ of the application's last eval" => sub {
    $alike->(<<~'PERL');
        eval { die "earlier\n" };
        my $output = `true`;
        print $@;
        PERL
  };
};

runtests;
