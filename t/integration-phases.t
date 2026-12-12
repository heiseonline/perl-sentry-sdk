use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Errno                          ();
use JSON::PP                       ();
use Local::Capture                 qw(capture stderr_of);
use Sentry::Integration::Base      ();
use Sentry::Internal::Process      ();
use Sentry::Instrumentation::Local qw(local_value);
use Sentry::Internal::Phases       ();
use Sentry::SDK;

{

  package My::Lib;
  $INC{'My/Lib.pm'} = __FILE__;

  # What the original saw and does, set by each example
  our ($Want, @Args, $Does);

  sub call ($class, @args) {
    $Want = wantarray;
    @Args = @args;
    return $Does->(@args);
  }

  # The phases each example declares, and what they saw
  package My::Phased;
  use Sentry::Internal::Base 'Sentry::Integration::Base';

  our (%Phases, @Seen);

  sub install ($self) {
    $self->patch('My::Lib', 'My::Lib', 'call', {%Phases});
  }
}

my $Exception = bless {}, 'My::Exception';

sub init_with (%phases) {
  Sentry::Internal::Process->reset_for_tests;
  %My::Phased::Phases = %phases;
  @My::Phased::Seen   = ();
  Sentry::SDK->init({
    dsn                  => 'https://key@example.com/1',
    default_integrations => 0,
    integrations         => [My::Phased->new],
  });
  return;
}

# What the phases return unless an example says otherwise: they change
# nothing
my %UNCHANGED = (
  before    => sub (@) {undef},
  arguments => sub ($state, @args) {@args},
  after     => sub (@) { },
  finally   => sub (@) { },
  result    => sub ($state, $outcome) { $outcome->result },
);

# All phases, each noting its name and what it got after the integration
# and context
sub noting (%returns) {
  my %scalar_in_void = map { ($_ => delete $returns{$_}) }
    grep { exists $returns{$_} } 'scalar_in_void';
  return (
    %scalar_in_void,
    map {
      my $phase   = $_;
      my $returns = $returns{$phase} // $UNCHANGED{$phase};
      (
        $phase => sub ($integration, $context, @args) {
          push @My::Phased::Seen, [
            $phase,
            map {
              ref eq 'Sentry::Instrumentation::Outcome' ? outcome($_) : $_
            } @args
          ];
          return $returns->(@args);
        }
      )
    } keys %UNCHANGED
  );
}

# What a phase saw
sub seen ($phase) {
  my ($seen) = grep { $_->[0] eq $phase } @My::Phased::Seen;
  return $seen;
}

sub outcome ($outcome) {
  return {
    returned => $outcome->has_returned,
    failed   => $outcome->has_failed,
    error    => $outcome->error,
    want     => $outcome->want,
    result   => [$outcome->result],
  };
}

describe 'The phases of a patched method' => sub {
  before each => sub {
    $My::Lib::Does = sub (@args) { ('done', @args) }
  };

  it 'run around the original in their order, with its state' => sub {
    init_with(noting(
      before    => sub (@) {'state'},
      arguments => sub ($state, @args) { (@args, 'added') },
      result    => sub ($state, $outcome) { ('replaced', $outcome->result) },
    ));

    my @result = My::Lib->call('a');

    is_deeply [\@result, \@My::Lib::Args, \@My::Phased::Seen],
      [
        [qw(replaced done a added)],
        [qw(a added)],
        [
          [before    => 'My::Lib', 'a'],
          [arguments => 'state',   'My::Lib', 'a'],
          map { [
            $_, 'state',
            {
              returned => !!1,
              failed   => !!0,
              error    => undef,
              want     => 1,
              result   => [qw(done a added)],
            }
          ] } qw(after finally result)
        ],
      ];
  };

  it 'leave the call alone when before returns nothing' => sub {
    init_with(noting(before => sub (@) { () }));

    is_deeply [[My::Lib->call('a')], \@My::Phased::Seen],
      [[qw(done a)], [[before => 'My::Lib', 'a']]];
  };

  it 'record the call when before returns undef as its state' => sub {
    init_with(noting(before => sub (@) {undef}));
    My::Lib->call;

    is_deeply [map { $_->[0] } @My::Phased::Seen],
      [qw(before arguments after finally result)];
  };

  it_each 'keep the context of the caller: %s',
    [qw(list scalar void)] => sub ($context) {
      init_with(noting());
      $My::Lib::Does = sub (@) { wantarray ? (1, 2) : 'one' };
      my $want = { list => !!1, scalar => !!0, void => undef }->{$context};

      my @result
      = $context eq 'list'   ? My::Lib->call
      : $context eq 'scalar' ? scalar My::Lib->call
      :                        do { My::Lib->call; () };

      is_deeply [\@result, $My::Lib::Want, seen('after')->[2]{want}],
      [
        { list => [1, 2], scalar => ['one'], void => [] }->{$context},
        $want, $want,
      ];
    };

  it 'call the original in scalar context for a void caller if asked' => sub {
    init_with(noting(scalar_in_void => 1));
    $My::Lib::Does = sub (@) { wantarray ? 'list' : 'scalar' };
    My::Lib->call;

    is_deeply [$My::Lib::Want, seen('after')->[2]{result}], [!!0, ['scalar']];
  };

  it
    'pass the application\'s exception unchanged, after and finally seeing it'
    => sub {
      init_with(noting());
      $My::Lib::Does = sub (@) { die $Exception };
      my @handled;
      local $SIG{__DIE__} = sub ($error) { push @handled, [$error, $^S] };
      my $ok = eval { My::Lib->call; 1 };

      is_deeply [$ok, $@, \@handled, [map { seen($_) } qw(after finally)]],
      [
        undef,
        $Exception,
        [[$Exception, 1]],
        [
          map { [
            $_, undef,
            {
              returned => !!0,
              failed   => !!1,
              error    => $Exception,
              want     => undef,
              result   => [],
            }
          ] } qw(after finally)
        ],
      ];
      ok $@ == $Exception, 'the same object';
    };

  it 'leave $! and $? to the original and to the caller' => sub {
    my $clobbering = sub (@) { ($!, $?) = (0, 0); 'state' };
    init_with(before => $clobbering, after => $clobbering);
    $My::Lib::Does = sub (@) {
      my $seen = [0+ $!, $?];
      ($!, $?) = (Errno::EACCES(), 512);
      return $seen;
    };

    ($!, $?) = (Errno::ENOENT(), 256);
    my $seen = My::Lib->call;

    is_deeply [$seen, [0+ $!, $?]],
      [[Errno::ENOENT(), 256], [Errno::EACCES(), 512]];
  };
};

describe 'What a phase sets with Sentry::Instrumentation::Local' => sub {
  our $During = 'before';

  it 'lasts until the call returned, also through nested calls' => sub {
    init_with(
      before =>
        sub ($i, $c, $class, $value) { local_value(\$During, $value) },
      after => sub (@) { push @My::Phased::Seen, $During },
    );
    $My::Lib::Does = sub ($depth) {
      push @My::Phased::Seen, $During;
      My::Lib->call('inner') if $depth eq 'outer';
      return;
    };
    My::Lib->call('outer');

    is_deeply [\@My::Phased::Seen, $During],
      [[qw(outer inner inner outer)], 'before'];
  };

  it 'is undone when the call dies' => sub {
    init_with(before => sub (@) { local_value(\$During, 'during') });
    $My::Lib::Does = sub (@) { die $Exception };
    eval { My::Lib->call };

    is $During, 'before';
  };
};

describe 'The arguments given to before' => sub {
  it "are the caller's variables" => sub {
    init_with(
      before => sub {    ## no critic (Subroutines::RequireArgUnpacking)
        $_[3] = 'changed';
        return 1;
      }
    );
    $My::Lib::Does = sub (@) { };
    My::Lib->call(my $value = 'given');

    is $value, 'changed';
  };
};

describe 'Phases of a wrapper without client' => sub {
  it 'run with what they were given' => sub {
    Sentry::Internal::Process->reset_for_tests;
    my @seen;
    my $phases = Sentry::Internal::Phases->new(
      'My::Owner',
      'My::Owner My::Lib::call',
      {
        before => sub ($integration, $context, @) {
          push @seen, [$integration, $context];
          return;
        }
      }
    );
    my $wrapper = $phases->wrapper('integration');
    my @result  = $wrapper->(sub (@args) { ('orig', @args) }, 'a');

    is_deeply [\@result, \@seen], [[qw(orig a)], [['integration', undef]]];
  };
};

describe 'A phase failing' => sub {
  before each => sub {
    $My::Lib::Does = sub (@args) { ('done', @args) }
  };

  it_each 'in %s leaves the call to the application, logged once',
    [qw(before arguments after finally result)] => sub ($failing) {
      init_with(noting(
        before   => sub (@) {'state'},
        $failing => sub (@) { die "broken\n" },
      ));
      my @handled;
      local $SIG{__DIE__} = sub ($error) { push @handled, $error };
      my (@result, @after);
      my $log = stderr_of {
        ($@, $!, $?) = ('earlier', Errno::ENOENT(), 256);
        @result = My::Lib->call('a');
        @after  = ($@, 0+ $!, $?);
      };

      is_deeply [\@result, \@My::Lib::Args, @after, \@handled, $log],
      [
        [qw(done a)],
        ['a'],
        'earlier',
        Errno::ENOENT(),
        256,
        [],
        "[Sentry] ERROR: My::Phased My::Lib::call: $failing failed, the call was not affected: broken\n",
      ];
    };

  it 'in after leaves finally to end the call' => sub {
    init_with(noting(after => sub (@) { die "broken\n" }));
    stderr_of { My::Lib->call };

    is_deeply [map { $_->[0] } @My::Phased::Seen],
      [qw(before arguments after finally result)];
  };

  it 'in before leaves the other phases out' => sub {
    init_with(noting(before => sub (@) { die "broken\n" }));
    stderr_of { My::Lib->call };

    is_deeply \@My::Phased::Seen, [['before', 'My::Lib']];
  };
};

describe 'Phases given to patch' => sub {
  it 'disable the integration at init if misspelt' => sub {
    my $log = stderr_of {
      init_with(befor => sub { })
    };

    is_deeply [$log =~ /(unknown befor)/, My::Phased->is_disabled],
      ['unknown befor', !!1];
  };

  it 'disable the integration at init if around comes with phases' => sub {
    my $log = stderr_of {
      init_with(around => sub { }, after => sub { })
    };

    is_deeply [
      $log =~ /(around takes the place of all phases, not with after)/,
      My::Phased->is_disabled
      ],
      ['around takes the place of all phases, not with after', !!1];
  };

  it 'may be around instead, which calls the original itself' => sub {
    init_with(
      around => sub ($integration, $context, $orig, @args) {
        return ('around', $orig->(@args));
      }
    );
    $My::Lib::Does = sub (@args) { ('done', @args) };

    is_deeply [My::Lib->call('a')], [qw(around done a)];
  };
};

# Runs t/lib/Fixture/Phases/host-exception.pl with or without the SDK
sub host_exception ($with_sdk, $scenario) {
  my ($stdout, $stderr) = capture {
    system $^X, (map {"-I$_"} grep { !ref } @INC),
      "$FindBin::RealBin/lib/Fixture/Phases/host-exception.pl",
      $with_sdk ? 1 : 0, $scenario;
  };
  $stderr =~ s/\[\w{3} \w{3} [^\]]+\]/[time]/g;
  return [
    $stdout ? JSON::PP->new->decode($stdout) : undef,
    $stderr =~ s/0x[0-9a-f]+/0x.../gr,
  ];
}

# The application of the program: Plack, DBI with SQLite, CGI::Carp
my $Host_missing = eval {
  require Plack::Middleware::StackTrace;
  require DBD::SQLite;
  require CGI::Carp;
  1;
} ? undef : 'Plack, DBD::SQLite or CGI::Carp not installed';

describe 'An exception of the application through instrumented layers' =>
  { skip => $Host_missing } => sub {
    it_each 'reaches its die handler as without the SDK, %s',
    [qw(uncaught caught)] => sub ($scenario) {
      is_deeply host_exception(1, $scenario), host_exception(0, $scenario);
    };

    it 'is stamped once by CGI::Carp, as without the SDK' => sub {
      is_deeply host_exception(1, 'cgi-carp'), host_exception(0, 'cgi-carp');
    };

    it 'leaves Plack::Middleware::StackTrace the stack where it was thrown' =>
    sub {
      my ($with, $without) = map { [
        split /\n/,
        host_exception($_, 'stacktrace')->[0]{trace} =~ s/0x[0-9a-f]+/0x.../gr
      ] } 1, 0;

      is_deeply [grep {/^\t/} @$with], [grep {/^\t/} @$without];
    TODO: {
        local $TODO
        = 'the SDK calls the handler from its own frame, which '
        . 'keeps Plack::Middleware::StackTrace from taking the place '
        . 'perl appended off the message';
        is $with->[0], $without->[0], 'the message';
      }
    };
  };

runtests;
