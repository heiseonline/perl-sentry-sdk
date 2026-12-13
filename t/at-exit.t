use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::AtExit;
use Sentry::SDK;

# Runs $program in a perl of its own with the SDK, whose END block runs the
# steps: [exit status, lines of STDOUT and STDERR]
sub exited($program) {
  my $preamble =
    'use Sentry::Internal::Base; use feature "say"; use Sentry::SDK;';
  open my $child,
    '-|',
    $^X,
    (map { "-I$_" } grep { !ref } @INC),
    '-e',
    "open STDERR, '>&', STDOUT or die; $preamble $program" or
    die "Cannot run perl: $!";
  my @lines = map {
    chomp;
    $_;
  } readline $child;
  close $child;
  return [$? >> 8, \@lines];
}

describe 'Sentry::Internal::AtExit' => sub {
  it 'runs the steps by priority, then in the order of registration' => sub {
    is_deeply exited(<<~'PERL'), [
      my $step = sub ($name) { sub { say $name } };
      Sentry::Internal::AtExit->register(300, 'flush', $step->('flush'));
      Sentry::Internal::AtExit->register(100, 'first request', $step->('first request'));
      Sentry::Internal::AtExit->register(200, 'session', $step->('session'));
      Sentry::Internal::AtExit->register(100, 'second request', $step->('second request'));
      Sentry::Internal::AtExit->register(200, 'session', $step->('session, replaced'));
      END { say 'END block of the program' }
      PERL
      0,
      [
        'END block of the program',
        'first request',
        'second request',
        'session, replaced',
        'flush',
      ],
    ];
  };

  # The application's callbacks must not run, nor may a signal the server
  # handled end the process while it sends
  it 'runs them while exiting, ignoring the signals of the server' => sub {
    is_deeply exited(<<~'PERL'), [
      sub serve {
        local $SIG{USR1} = sub { };
        Sentry::Internal::Runtime->ignores_after_server('USR1');
      }
      serve();
      Sentry::Internal::AtExit->register(100, 'stopped', sub {
        say 'exiting: ', Sentry::Internal::AtExit::is_exiting() ? 'yes' : 'no';
        say "USR1: $SIG{USR1}";
        kill USR1 => $$;
        say 'not stopped';
      });
      say 'exiting: ', Sentry::Internal::AtExit::is_exiting() ? 'yes' : 'no';
      PERL
      0,
      ['exiting: no', 'exiting: yes', 'USR1: IGNORE', 'not stopped'],
    ];
  };

  # A server's handler set with local is gone once the process left the
  # server's code, before any END block runs; until then it stays
  it 'lets a stopping process reach them, though signalled before' => sub {
    is_deeply exited(<<~'PERL'), [0, ['stopping', 'left', 'signalled', 'step']];
      Sentry::Internal::AtExit->register(100, 'step', sub { say 'step' });
      END { kill USR1 => $$; say 'signalled' }
      sub serve {
        local $SIG{USR1} = sub { say 'stopping' };
        Sentry::Internal::Runtime->ignores_after_server('USR1');
        kill USR1 => $$;
      }
      serve();
      kill USR1 => $$;
      say 'left';
      PERL
  };

  # Their handlers are the application's
  it 'leaves alone the signals the server did not set with local' => sub {
    is_deeply exited(<<~'PERL'), [0, ['USR1', 'DEFAULT']];
      sub serve {
        local $SIG{USR1} = sub { };
        Sentry::Internal::Runtime->ignores_after_server('USR1', 'USR2');
      }
      serve();
      say join ' ', Sentry::Internal::Runtime->signals_ignored_after_server;
      say $SIG{USR2} // 'DEFAULT';
      PERL
  };

  # Each step leaves what is the parent's alone (see Sentry::Internal::Process)
  it 'runs them in a forked child as well, after the fork resets' => sub {
    is_deeply exited(<<~'PERL'), [0, ['reset', 'step', 'parent', 'step']];
      Sentry::Internal::Process->register_reset(0, 'reset', sub { say 'reset' });
      Sentry::Internal::AtExit->register(100, 'step', sub { say "step" });
      my $pid = fork // die "fork: $!";
      exit 0 if !$pid;
      waitpid $pid, 0;
      say 'parent';
      PERL
  };

  it 'runs the others if one fails, keeping the exit status' => sub {
    is_deeply exited(<<~'PERL'), [
      Sentry::Internal::AtExit->register(100, 'failing step', sub { die "broken\n" });
      Sentry::Internal::AtExit->register(200, 'later step', sub { say 'later step' });
      exit 3;
      PERL
      3,
      ['[Sentry] ERROR: At exit, failing step failed: broken', 'later step'],
    ];
  };

  it 'has the steps of the SDK in this order' => sub {
    # Registered when loaded: a process serves either CGI or FastCGI
    require Sentry::Integration::CGI;
    require Sentry::Integration::FCGI;

    is_deeply [Sentry::Internal::AtExit->steps],
      [
        'Sentry::Integration::CGI',
        'Sentry::Integration::FCGI',
        'Sentry::SDK session',
        'Sentry::SDK flush',
      ];
  };

  it 'checks steps when registered' => sub {
    my @errors = map {
      my @arguments = $_->@*;
      eval {
        Sentry::Internal::AtExit->register(@arguments);
        1;
      };
      $@ =~ s/ at .*//sr;
    } ['high', 'x', sub {}], [undef, 'x', sub {}], [1, 'x', 'code'];
    is_deeply \@errors, [
      'The priority of the exit step x is no integer',
      'The priority of the exit step x is no integer',
      'The exit step x is no code reference',
    ];
  };
};

runtests;
