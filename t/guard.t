use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture qw(capture);
use Sentry::Internal::Guard;
use Sentry::Internal::ReportedExceptions;
use Sentry::Scope;

describe 'Sentry::Internal::Guard->call' => sub {
  my @calls;
  my $on_unwind = sub ($failed, $error) {
    push @calls, [unwind => $failed, $error];
  };
  my $on_return = sub (@result) { push @calls, [return => @result] };

  before each => sub { @calls = () };

  it 'returns the result in the caller\'s context, after on_return' => sub {
    my @list = Sentry::Internal::Guard->call(
      sub { (1, 2) },
      $on_unwind,
      $on_return,
    );
    my $scalar = Sentry::Internal::Guard->call(
      sub { wantarray ? 'list' : 'scalar' },
      $on_unwind,
    );

    is_deeply [\@list, $scalar, \@calls],
      [[1, 2], 'scalar', [[return => 1, 2]]];
  };

  it 'lets an exception pass, telling on_unwind while perl unwinds' => sub {
    my @handled;
    local $SIG{__DIE__} = sub ($message) { push @handled, $message };
    my $ok = eval {
      Sentry::Internal::Guard->call(
        sub { die "failed\n" },
        $on_unwind,
        $on_return,
      );
      1;
    };

    is_deeply [$ok, $@, \@handled, \@calls],
      [undef, "failed\n", ["failed\n"], [[unwind => !!1, "failed\n"]]];
  };

  it 'keeps exception objects' => sub {
    my $exception = bless {}, 'My::Error';
    eval { Sentry::Internal::Guard->call(sub { die $exception }, $on_unwind) };

    is_deeply [\@calls, $@ == $exception], [[[unwind => !!1, $exception]], !!1];
  };

  it 'does not take an earlier exception in $@ for its own' => sub {
    eval { die "earlier\n" };
    my $earlier = $@;
    my $result = Sentry::Internal::Guard->call(sub { $@ }, $on_unwind);
    for (1) {
      no warnings 'exiting'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      Sentry::Internal::Guard->call(sub { last }, $on_unwind);
    }

    is_deeply [$result, \@calls], [$earlier, [[unwind => !!0, undef]]];
  };

  it 'keeps $! and $? of the code' => sub {
    Sentry::Internal::Guard->call(
      sub { ($!, $?) = (2, 256) },
      $on_unwind,
      sub (@) { ($!, $?) = (0, 0) },
    );

    is_deeply [0 + $!, $?], [2, 256];
  };
};

# Runs $program, in which guarded BLOCK runs the block inside
# Sentry::Internal::Guard->call printing what on_unwind gets
sub run_program($program, %options) {
  my $die_handler = $options{die_handler} ? <<~'PERL' : '';
    use Sentry::Integration::DieHandler;
    Sentry::Integration::DieHandler->new->setup_once;
    PERL
  my ($stdout) = capture {
    system $^X, '-Ilib', '-e', <<~"PERL";
      use Sentry::Internal::Guard;
      $die_handler
      sub guarded :prototype(&) {
        Sentry::Internal::Guard->call(shift,
          sub { print join(',', map { \$_ // 'undef' } \@_), "\\n" });
      }
      $program
      PERL
  };
  return [$stdout, $? >> 8];
}

describe 'A program exiting inside Sentry::Internal::Guard->call' => sub {
  it 'fails with an error status' => sub {
    is_deeply run_program('guarded { exit 3 }'), ["1,undef\n", 3];
  };

  it 'does not fail with status 0' => sub {
    is_deeply run_program('guarded { exit 0 }'), [",undef\n", 0];
  };
};

describe 'With the die handler of the SDK, Sentry::Internal::Guard->call' => sub {
  it 'gets an exception ending the program' => sub {
    is_deeply run_program('guarded { die "uncaught\n" }', die_handler => 1), [
      "1,uncaught\n\n",
      255,
    ];
  };

  it 'gets it also when code further in catches one of its own' => sub {
    is_deeply run_program(<<~'PERL', die_handler => 1), ["1,uncaught\n\n", 255];
    guarded {
      Sentry::Internal::Guard->call(sub { die "uncaught\n" },
        sub { eval { die "inner\n" } });
    }
    PERL
  };

  # E.g. a CGI script exiting after a request that handled an error
  it 'does not fail at an exit after an exception caught inside' => sub {
    is_deeply
      run_program(
        'guarded { eval { die "caught\n" }; exit 0 }',
        die_handler => 1,
      ),
      [",undef\n", 0];
  };

  it 'fails with the exception that was in $@ before, thrown again' => sub {
    is_deeply
      run_program(
        'eval { eval { die "again\n" }; guarded { die $@ } }',
        die_handler => 1,
      ),
      ["1,again\n\n", 0];
  };
};

describe 'Sentry::Internal::Guard->capturing' => sub {
  it 'marks the exception reported in the isolation scope it failed in' => sub {
    my $error = bless {}, 'My::Error';
    my ($in_isolation, $in_other);
    Sentry::Scope->with_isolation_scope(sub ($isolation) {
      eval {
        Sentry::Internal::Guard->capturing(sub { die $error }, sub (@) {});
      };
      $in_isolation = Sentry::Internal::ReportedExceptions->was_captured(
        $error,
        $isolation,
      );
    });
    Sentry::Scope->with_isolation_scope(sub ($other) {
      $in_other = Sentry::Internal::ReportedExceptions->was_captured(
        $error,
        $other,
      );
    });

    is_deeply [$in_isolation, $in_other], [!!1, !!0];
  };
};

runtests;
