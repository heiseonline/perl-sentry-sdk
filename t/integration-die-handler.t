use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use JSON::PP ();
use Local::Capture qw(capture);
use Local::Mock qw(spy);

use Carp qw(croak);
use Fixture::DieHandler qw(
  calls_confess calls_croak calls_throws_parsed calls_throws_string
  captured_frames dies_with_other_text throws_newline throws_string wraps
  wraps_unregistered
);
use Scalar::Util qw(refaddr);
use Sentry::Internal::Exception;
use Sentry::Integration::DieHandler;
use Sentry::Internal::Stacktrace::Registry;
use Try::Tiny;
use File::Spec ();
use Sentry::Internal::Process ();

my $FIXTURE = $INC{'Fixture/DieHandler.pm'};
my $ABS_FIXTURE = File::Spec->rel2abs($FIXTURE);

package My::Wrapper {
  use Sentry::Internal::Base -base;
  has 'message';
  sub new($class, $message) {
    bless { message => $message }, $class;
  }
}

package My::Failure {
  use Sentry::Internal::Base -base;
  has 'text'; # returns the stringification

  # Stringified only for the text, not when tested for truth
  use overload '""' => sub ($self, @) { $self->text->() },
    bool => sub { 1 },
    fallback => 1;
}

sub failure($text) {
  return My::Failure->new(text => sub { $text });
}

# Mojolicious is optional
my $Has_mojolicious = eval {
  require Mojo::Exception;
  1;
};

sub install_handler($previous = undef) {
  $SIG{__DIE__} = $previous;
  Sentry::Internal::Process->reset_for_tests;
  Sentry::Integration::DieHandler->new->setup_once;
}

describe 'Sentry::Integration::DieHandler' => sub {
  after each => sub { $SIG{__DIE__} = undef };

  describe 'leaves exceptions untouched' => sub {
    before each => sub { install_handler() };

    it 'string without newline' => sub {
      eval { throws_string() };
      is_deeply [ref $@, $@], ['', "boom at $FIXTURE line 17.\n"];
    };

    it 'string with newline' => sub {
      eval { die "boom\n" };
      is_deeply [ref $@, $@], ['', "boom\n"];
    };

    it 'objects' => sub {
      my $exception = bless {}, 'My::Exception';
      eval { die $exception };
      is refaddr($@), refaddr($exception);
    };

    it 'unblessed references' => sub {
      my $exception = { code => 42 };
      eval { die $exception };
      is refaddr($@), refaddr($exception);
    };

    it 'failing require' => sub {
      eval { require Does::Not::Exist };
      is_deeply [ref $@, !!($@ =~ /^Can't locate Does\/Not\/Exist\.pm/)],
        ['', !!1];
    };

    it 'croak' => sub {
      eval { croak 'carped' };
      is_deeply [ref $@, !!($@ =~ /^carped at /)], ['', !!1];
    };

    it 'die inside a string eval' => sub {
      eval 'die "string eval\n"'; ## no critic (BuiltinFunctions::ProhibitStringyEval)
      is $@, "string eval\n";
    };
  };

  describe 'chaining' => sub {
    it 'calls the handler installed before' => sub {
      my @seen;
      install_handler(sub { push @seen, @_ });

      eval { die "boom\n" };
      is_deeply [\@seen, $@], [["boom\n"], "boom\n"];
    };

    # E.g. Plack::Middleware::StackTrace takes the place off the message
    # by caller()
    it 'calls the handler installed before as perl would' => sub {
      my @seen;
      install_handler(sub (@) { push @seen, [(caller 0)[0 .. 2], $^S] });

      eval { throws_string() };
      is_deeply \@seen, [['Fixture::DieHandler', $FIXTURE, 17, 1]];
    };

    # Before perl 5.42, perl calls this handler for them, which no longer
    # runs while that one does
    it 'leaves the dies of the handler before alone, as perl' => sub {
      install_handler(sub (@) { eval { die "inside\n" } });
      my $records = spy('Sentry::Internal::Stacktrace::Registry', 'record');

      eval { die "boom\n" };
      is_deeply [map { $_->[1] } $records->calls->@*], ["boom\n"];
    };

    # E.g. Mojolicious::Plugin::SentrySDK around a request and around an
    # exception page rendered in it
    it 'records each die once when put in front again' => sub {
      install_handler();
      my $records = spy('Sentry::Internal::Stacktrace::Registry', 'record');
      local $SIG{__DIE__} = sub {};
      Sentry::Integration::DieHandler->in_front(sub {
        Sentry::Integration::DieHandler->in_front(sub {
          eval { die "boom\n" };
        });
      });

      is_deeply [map { $_->[1] } $records->calls->@*], ["boom\n"];
    };

    it 'lets the previous handler replace the exception' => sub {
      install_handler(sub { die { wrapped => shift } });

      eval { die "boom\n" };
      is_deeply $@, { wrapped => "boom\n" };
    };

    describe 'with a handler wrapping strings in objects' => sub {
      my $class;
      my $wrapping = sub ($thrown) {
        die ref $thrown ? $thrown : $class->new($thrown);
      };

      # As Mojolicious's: code of that package
      my $mojolicious = do {
        package Mojolicious; ## no critic (Modules::ProhibitMultiplePackages)
        sub ($thrown) {
          die ref $thrown ? $thrown : Mojo::Exception->new($thrown);
        };
      };

      my $reported = sub ($exception) {
        return [
          ref $exception,
          map {
            [
              $_->type,
              $_->value,
              $_->module,
              ($_->caller_frames // [[]])->[0][2],
            ]
          } Sentry::Internal::Exception->new(thrown => $exception),
        ];
      };

      # Mojolicious's does so with every string, which tells no more than
      # the string
      it 'reports a string Mojolicious wrapped as the string' => sub {
        return pass 'needs Mojolicious' unless $Has_mojolicious;
        install_handler($mojolicious);
        eval { throws_newline() };
        is_deeply $reported->($@), [
          'Mojo::Exception',
          ['Error', 'boom', undef, 18],
        ];
      };

      # Their class, cause or other data may be what Sentry should see
      it 'reports objects other handlers make as they are' => sub {
        $class = 'My::Wrapper';
        install_handler($wrapping);
        eval { throws_newline() };
        my ($class_thrown, $exception) = $reported->($@)->@*;
        is_deeply [$class_thrown, [$exception->@[0, 1]]],
          ['My::Wrapper', ['My::Wrapper', 'boom']];
      };

      it 'reports objects the application throws as they are' => sub {
        return pass 'needs Mojolicious' unless $Has_mojolicious;
        install_handler($mojolicious);
        eval { Fixture::DieHandler::throws_mojo_exception() };
        is_deeply $reported->($@), [
          'Mojo::Exception',
          ['Mojo::Exception', 'thrown', 'Mojo::Exception', 80],
        ];
      };
    };

    it 'calls a handler given by name' => sub {
      our @named_seen = ();
      no warnings 'once';
      *main::named_handler = sub { push @named_seen, @_ };
      install_handler('main::named_handler');

      eval { die "boom\n" };
      is_deeply \@named_seen, ["boom\n"];
    };

    # Like CGI::Carp's die, which is also called directly (as CORE::GLOBAL::die)
    # Before 5.42, perl calls no handler that is running already; from 5.42
    # on, it calls none while it runs one as a handler
    it 'calls the handler before while it runs as perl' => sub {
      my $run = sub ($with_sdk) {
        my @seen;
        my $handler = sub ($message) {
          push @seen, $message;
          CORE::die "decorated: $message";
        };
        $with_sdk ? install_handler($handler) : ($SIG{__DIE__} = $handler);
        eval { die "first\n" };
        eval { $handler->("boom\n") };
        return [\@seen, $@];
      };
      my $without = $run->(0);
      my $records = spy('Sentry::Internal::Stacktrace::Registry', 'record');

      is_deeply [$run->(1), [map { $_->[1] } $records->calls->@*]],
        [$without, ["first\n", "decorated: boom\n"]];
    };

    # Kept alive, the exception it was handed is no longer handed over
    it 'records the dies of a handler called directly that kept one' => sub {
      my @kept;
      my $handler = sub { ## no critic (Subroutines::RequireArgUnpacking)
        push @kept, \$_[0];
        CORE::die "decorated: $_[0]";
      };
      install_handler($handler);
      my $records = spy('Sentry::Internal::Stacktrace::Registry', 'record');

      eval { die "first\n" };
      eval { $handler->("boom\n") };
      is_deeply [map { $_->[1] } $records->calls->@*],
        ["first\n", "decorated: boom\n"];
    };

    it 'leaves a handler called without arguments without them' => sub {
      my @counts;
      install_handler(sub { push @counts, scalar @_ });
      $SIG{__DIE__}->();
      is_deeply \@counts, [0];
    };

    it 'ignores DEFAULT and IGNORE' => sub {
      install_handler('DEFAULT');
      eval { die "boom\n" };
      is $@, "boom\n";
    };
  };

  describe 'stack traces' => sub {
    before each => sub { install_handler() };

    it 'reports where a string exception was thrown' => sub {
      eval { calls_throws_string() };
      my @frames = captured_frames($@)->@*;

      is_deeply [map { [$_->@{qw(abs_path lineno function)}] } @frames[-2, -1]],
        [
          [$ABS_FIXTURE, 19, 'Fixture::DieHandler::calls_throws_string'],
          [$ABS_FIXTURE, 17, 'Fixture::DieHandler::throws_string'],
        ];
    };

    it 'contains no frames of the SDK' => sub {
      eval { throws_string() };
      is_deeply
        [
          grep {
            join(q{ }, map { $_ // q{} } $_->@{qw(module function)}) =~
              /Sentry::/
          } captured_frames($@)->@*,
        ],
        [];
    };

    it 'keeps the original location on rethrow' => sub {
      eval {
        eval { throws_string() };
        die $@;
      };
      my $innermost = captured_frames($@)->[-1];

      is $innermost->{lineno}, 17;
    };

    it 'keeps the original location on rethrow from a Try::Tiny catch block' => sub {
      eval {
        try {
          throws_newline();
        } catch {
          die $_;
        };
      };
      my $innermost = captured_frames($@)->[-1];

      is $innermost->{lineno}, 18;
    };

    it 'reports the latest of two places throwing the same message' => sub {
      eval { throws_newline() };
      eval { Fixture::DieHandler::throws_newline_elsewhere() };
      my $innermost = captured_frames($@)->[-1];

      is $innermost->{lineno}, 84;
    };

    # The frames from the one of the eval in the fixture on: those further
    # out are the test's and its framework's
    my $frames_from = sub ($line, $frames) {
      my @frames =
        map { [$_->@{qw(module function abs_path lineno)}] } $frames->@*;
      shift @frames
        while @frames &&
          !($frames[0][2] eq $ABS_FIXTURE && $frames[0][3] == $line);
      return \@frames;
    };
    my $caught = sub ($function, $line) {
      return [
        'Fixture::DieHandler',
        "Fixture::DieHandler::$function",
        $ABS_FIXTURE,
        $line,
      ];
    };
    my @parsed_frames = (
      [
        'Fixture::DieHandler',
        'Fixture::DieHandler::calls_throws_parsed',
        $ABS_FIXTURE,
        44,
      ],
      [
        'Fixture::DieHandler',
        'Fixture::DieHandler::throws_parsed',
        $ABS_FIXTURE,
        40,
      ],
    );

    it "ends the stack where croak was called, without Carp's frames" => sub {
      is_deeply
        $frames_from->(
          88,
          captured_frames(Fixture::DieHandler::caught_croak()),
        ),
        [
          $caught->(caught_croak => 88),
          [
            'Fixture::DieHandler',
            'Fixture::DieHandler::calls_croak',
            $ABS_FIXTURE,
            28,
          ],
          [
            'Fixture::DieHandler::Lib',
            'Fixture::DieHandler::Lib::checks',
            $ABS_FIXTURE,
            24,
          ],
        ];
    };

    it "ends the stack where confess was called, without Carp's frames" => sub {
      is_deeply
        $frames_from->(
          93,
          captured_frames(Fixture::DieHandler::caught_confess()),
        ),
        [
          $caught->(caught_confess => 93),
          [
            'Fixture::DieHandler',
            'Fixture::DieHandler::calls_confess',
            $ABS_FIXTURE,
            29,
          ],
          [
            'Fixture::DieHandler::Lib',
            'Fixture::DieHandler::Lib::confesses',
            $ABS_FIXTURE,
            25,
          ],
        ];
    };

    it 'prefers the recorded throw to the frames of an unknown class' => sub {
      my $frames = [['main', 'other.pl', 3, 'main::f']];
      my $caught_parsed = Fixture::DieHandler::caught_throws_parsed($frames);

      is_deeply $frames_from->(98, captured_frames($caught_parsed)), [
        $caught->(caught_throws_parsed => 98),
        @parsed_frames,
      ];
    };

    # In caller() layout, innermost first: each names the subroutine called
    # there, Sentry the one the line is in
    it 'takes the frames of an unknown class it did not see thrown' => sub {
      Sentry::Internal::Process->reset_for_tests;
      my $exception = Fixture::DieHandler::ParsedTrace->new([
        ['main', 'other.pl', 3, 'main::g'],
        ['main', 'other.pl', 9, 'main::f'],
      ]);

      is_deeply
        [
          map {
            +{ $_->%{qw(module function filename lineno)} }
          } captured_frames($exception)->@*,
        ],
        [
          {
            module => undef,
            function => undef,
            filename => 'other.pl',
            lineno => 9,
          },
          {
            module => undef,
            function => 'main::f',
            filename => 'other.pl',
            lineno => 3,
          },
        ];
    };

    it 'keeps the first throw of an object with frames on rethrow' => sub {
      my $frames = [['main', 'other.pl', 3, 'main::f']];
      my $rethrown = Fixture::DieHandler::caught_rethrown_parsed($frames);

      is_deeply $frames_from->(104, captured_frames($rethrown)), [
        $caught->(caught_rethrown_parsed => 104),
        @parsed_frames,
      ];
    };

    it 'falls back to the capture location without a recorded stack' => sub {
      Sentry::Internal::Process->reset_for_tests;
      my $innermost = captured_frames("unknown\n")->[-1];

      is_deeply [$innermost->@{qw(abs_path lineno function)}],
        [$ABS_FIXTURE, 72, 'Fixture::DieHandler::captured_frames'];
    };
  };

  describe 'messages of registered wrappers' => sub {
    before each => sub { install_handler() };

    # Type, value and the line of the throw of what an event reports
    my $reported = sub ($exception) {
      return [
        map {
          [$_->type, $_->value, ($_->caller_frames // [[]])->[0][2]]
        } Sentry::Internal::Exception->new(thrown => $exception)->chain,
      ];
    };

    it 'are reported as the object they wrap, which stays thrown' => sub {
      eval { Fixture::DieHandler::wraps_throwing(failure("failed\n")) };
      is_deeply [$@, $reported->($@)],
        ["Wrapped: failed\n", [['My::Failure', 'failed', 112]]];
    };

    # Perl appends the place to a message without newline
    it 'are reported as the object they wrap, with the place perl appended' => sub {
      eval { Fixture::DieHandler::wraps_throwing(failure('failed')) };
      is_deeply [$@, $reported->($@)],
        [
          "Wrapped: failed at $FIXTURE line 51.\n",
          [['My::Failure', 'failed', 112]],
        ];
    };

    # ", <$fh> line N" after reading from a file handle
    it 'are reported as the object they wrap, read from a file' => sub {
      open my $fh, '<', __FILE__ or die $!;
      readline $fh;
      eval { Fixture::DieHandler::wraps_throwing(failure('failed')) };
      close $fh;
      is_deeply [$@, $reported->($@)],
        [
          "Wrapped: failed at $FIXTURE line 51, <\$fh> line 1.\n",
          [['My::Failure', 'failed', 112]],
        ];
    };

    it 'are reported as the string they wrap' => sub {
      eval { Fixture::DieHandler::wraps_throwing("failed\n") };
      is_deeply $reported->($@), [['Error', 'failed', 112]];
    };

    it 'are reported as the innermost of nested wrappers' => sub {
      eval { Fixture::DieHandler::wraps_wraps_throwing(failure("failed\n")) };
      is_deeply $reported->($@), [['My::Failure', 'failed', 112]];
    };

    # Mojolicious's makes a Mojo::Exception of the message
    it 'are reported as what they wrap also wrapped by Mojolicious' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      install_handler(
        do {
          package Mojolicious; ## no critic (Modules::ProhibitMultiplePackages)
          sub ($thrown) {
            die ref $thrown ? $thrown : Mojo::Exception->new($thrown);
          };
        },
      );
      eval { Fixture::DieHandler::wraps_throwing(failure("failed\n")) };
      is_deeply [ref $@, $reported->($@)],
        ['Mojo::Exception', [['My::Failure', 'failed', 112]]];
    };

    # E.g. an exception an earlier eval left in $@
    it 'are reported as they are if made of another text' => sub {
      eval { dies_with_other_text(sub { die failure("failed\n") }) };
      is_deeply $reported->($@), [['Error', 'Wrapped: other', 62]];
    };

    it 'are reported as they are if the exception was not seen thrown' => sub {
      eval {
        wraps(sub {
          local $SIG{__DIE__};
          die failure("failed\n");
        });
      };
      is_deeply $reported->($@), [['Error', 'Wrapped: failed', 51]];
    };

    # Its text may tell of the time or count its calls
    it 'are reported as they are if the text of the object changes' => sub {
      my $calls = 0;
      my $changing = My::Failure->new(text => sub {
        'call ' . ++$calls . "\n";
      });
      eval { wraps(sub { die $changing }) };
      is_deeply $reported->($@), [['Error', 'Wrapped: call 1', 51]];
    };

    it 'are reported as they are if the text of the object dies' => sub {
      my $calls = 0;
      my $failing = My::Failure->new(text => sub {
        $calls++ ? die "no text\n" : "failed\n";
      });
      eval { wraps(sub { die $failing }) };
      is_deeply [$@, $reported->($@)],
        ["Wrapped: failed\n", [['Error', 'Wrapped: failed', 51]]];
    };

    # As the application chose to add its own words
    it 'of other subroutines are reported as they are' => sub {
      eval { wraps_unregistered(sub { die failure("failed\n") }) };
      is_deeply [map { [$_->@[0, 1]] } $reported->($@)->@*],
        [['Error', 'Wrapped: failed']];
    };
  };
};

# Runs t/lib/Fixture/DieHandler/host-handler.pl with or without the SDK:
# what the application's die handler, CGI::Carp or Mojolicious saw
sub host_handler($with_sdk, $scenario) {
  my ($stdout, $stderr) = capture {
    system $^X,
      (map { "-I$_" } grep { !ref } @INC),
      "$FindBin::RealBin/lib/Fixture/DieHandler/host-handler.pl",
      $with_sdk ? 1 : 0,
      $scenario;
  };
  # CGI::Carp's stamps name the second, also in the page from perl 5.42 on
  my $stamp = qr/\[\w{3} \w{3} [^\]]+\]/;
  return {
    seen => $stdout =~ /\A\{/
      ? JSON::PP->new->decode($stdout)
      : $stdout =~ s/$stamp/[time]/gr,
    stderr => $stderr =~ s/$stamp/[time]/gr,
  };
}

my $Host_missing = eval {
  require DBD::SQLite;
  require CGI::Carp;
  1;
}
  ? undef
  : 'DBD::SQLite or CGI::Carp not installed';

describe 'The application\'s die handler, with the SDK in front' => {
  skip => $Host_missing,
} => sub {
  it_each 'sees the die as without the SDK: %s',
    [qw(string object xs uncaught cgi-carp cgi-carp-xs)] => sub ($scenario) {
      is_deeply host_handler(1, $scenario), host_handler(0, $scenario);
    };

  # The SDK's wrapper is on the stack, as are its frames
  it 'sees an error of C code in a wrapped method as from its statement' => sub {
    my ($with, $without) = map {
      my ($seen) = host_handler($_, 'dbi')->{seen}{seen}->@*;
      [$seen->@{qw(message in_eval)}, $seen->{stack}[0]];
    } 1, 0;
    is_deeply $with, $without;
  };

  it 'leaves Mojolicious the exception it makes as without the SDK' => sub {
    return pass 'needs Mojolicious' unless $Has_mojolicious;
    is_deeply host_handler(1, 'mojolicious'), host_handler(0, 'mojolicious');
  };
};

runtests;
