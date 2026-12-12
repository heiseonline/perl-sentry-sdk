use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Mock qw(spy);

use Carp qw(croak);
use Mock::Sentry::Transport::HTTP;
use Sentry::Internal::JSON qw(decode_json encode_json);
use Scalar::Util           qw(refaddr);
use Sentry::Client;
use Sentry::Internal::Exception;
use Sentry::Integration::DieHandler;
use Sentry::Internal::Stacktrace::Registry;
use Try::Tiny;
use File::Spec                ();
use Sentry::Internal::Process ();

# Frames name files absolutely, also when perl got them relatively
my $ABS_FILE = File::Spec->rel2abs(__FILE__);

my ($DIE_LINE, $NEWLINE_DIE_LINE, $CALL_LINE, $CAPTURE_LINE);

sub throws_string       { $DIE_LINE         = __LINE__; die 'boom' }
sub throws_newline      { $NEWLINE_DIE_LINE = __LINE__; die "boom\n" }
sub calls_throws_string { $CALL_LINE        = __LINE__; throws_string() }

# A library reporting the caller's mistake, the textbook use of Carp
package My::Lib {
  use Carp qw(confess croak);
  our ($CROAK_LINE, $CONFESS_LINE);
  sub checks    { $CROAK_LINE   = __LINE__; croak 'bad argument' }
  sub confesses { $CONFESS_LINE = __LINE__; confess 'confessed' }
}

my ($CALLS_CROAK_LINE, $CALLS_CONFESS_LINE);
sub calls_croak   { $CALLS_CROAK_LINE   = __LINE__; My::Lib::checks() }
sub calls_confess { $CALLS_CONFESS_LINE = __LINE__; My::Lib::confesses() }

# An exception class whose own frames method rebuilds the stack from a
# message (here: one frame), missing the place it was thrown and naming
# packages after the subroutines, as hand-written adapters for older SDKs did
package My::ParsedTrace {
  sub new    ($class, $frames) { bless { frames => $frames }, $class }
  sub frames ($self)           { $self->{frames} }
}

my ($PARSED_DIE_LINE, $CALLS_PARSED_LINE);

sub throws_parsed ($frames) {
  $PARSED_DIE_LINE = __LINE__ + 1;
  die My::ParsedTrace->new($frames);
}

sub calls_throws_parsed ($frames) {
  $CALLS_PARSED_LINE = __LINE__ + 1;
  throws_parsed($frames);
}

package My::Wrapper {
  use Sentry::Internal::Base -base;
  has 'message';
  sub new ($class, $message) { bless { message => $message }, $class }
}

# Dies, as CGI::Application's call_hook, with a message made of the
# exception it caught
my ($WRAPPING_LINE, $OTHER_TEXT_LINE);

sub wraps ($code) {
  eval { $code->() };
  $WRAPPING_LINE = __LINE__ + 1;
  die "Wrapped: $@" if $@;
}

sub wraps_unregistered ($code) {
  eval { $code->() };
  die "Wrapped: $@" if $@;
}

# With an exception in $@ that its message is not made of
sub dies_with_other_text ($code) {
  eval { $code->() };
  $OTHER_TEXT_LINE = __LINE__ + 1;
  die "Wrapped: other\n";
}

Sentry::Integration::DieHandler->register_rethrowing_sub("main::$_",
  qr/Wrapped: /)
  for qw(wraps dies_with_other_text);

package My::Failure {
  use Sentry::Internal::Base -base;
  has 'text';    # returns the stringification

  # Stringified only for the text, not when tested for truth
  use overload
    '""'     => sub ($self, @) { $self->text->() },
    bool     => sub {1},
    fallback => 1;
}

sub failure ($text) {
  return My::Failure->new(text => sub {$text});
}

# Mojolicious is optional
my $Has_mojolicious = eval { require Mojo::Exception; 1 };

sub captured_frames ($exception) {
  my $transport = Mock::Sentry::Transport::HTTP->new;
  $CAPTURE_LINE = __LINE__ + 1;
  Sentry::Client->new(transport => $transport)->capture_exception($exception);
  my $stacktrace
    = $transport->events_sent->[0]{exception}{values}[0]{stacktrace};
  return decode_json(encode_json($stacktrace))->{frames};
}

sub install_handler ($previous = undef) {
  $SIG{__DIE__} = $previous;
  Sentry::Internal::Process->reset_for_tests;
  Sentry::Integration::DieHandler->new->setup_once;
}

describe 'Sentry::Integration::DieHandler' => sub {
  after each => sub {
    $SIG{__DIE__} = undef;
  };

  describe 'leaves exceptions untouched' => sub {
    before each => sub { install_handler() };

    it 'string without newline' => sub {
      eval { throws_string() };
      is_deeply [ref $@, $@],
        ['', "boom at ${\ __FILE__ } line $DIE_LINE.\n"];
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
      eval 'die "string eval\n"';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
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

    # E.g. Mojolicious::Plugin::SentrySDK around a request and around an
    # exception page rendered in it
    it 'records each die once when put in front again' => sub {
      install_handler();
      my $records = spy('Sentry::Internal::Stacktrace::Registry', 'record');
      local $SIG{__DIE__} = sub { };
      Sentry::Integration::DieHandler->in_front(sub {
        Sentry::Integration::DieHandler->in_front(sub {
          eval { die "boom\n" }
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

        package Mojolicious;    ## no critic (Modules::ProhibitMultiplePackages)
        sub ($thrown) {
          die ref $thrown ? $thrown : Mojo::Exception->new($thrown);
        };
      };

      my $reported = sub ($exception) {
        return [
          ref $exception,
          map { [
            $_->type, $_->value,
            $_->module, ($_->caller_frames // [[]])->[0][2]
          ] } Sentry::Internal::Exception->new(thrown => $exception)
        ];
      };

      # Mojolicious's does so with every string, which tells no more than
      # the string
      it 'reports a string Mojolicious wrapped as the string' => sub {
        return pass 'needs Mojolicious' unless $Has_mojolicious;
        install_handler($mojolicious);
        eval { throws_newline() };
        is_deeply $reported->($@),
          ['Mojo::Exception', ['Error', 'boom', undef, $NEWLINE_DIE_LINE]];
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
        my $line = __LINE__ + 1;
        eval { die Mojo::Exception->new("thrown\n") };
        is_deeply $reported->($@),
          [
            'Mojo::Exception',
            ['Mojo::Exception', 'thrown', 'Mojo::Exception', $line]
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
    it 'does not call the handler before while it runs, as perl' => sub {
      my @seen;
      my $handler;
      $handler = sub ($message) {
        push @seen, $message;
        CORE::die "decorated: $message";
      };
      install_handler($handler);

      eval { $handler->("boom\n") };
      is_deeply [\@seen, $@], [["boom\n"], "decorated: boom\n"];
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

      is_deeply [map { [$_->@{qw(abs_path lineno function)}] }
          @frames[-2, -1]],
        [
          [$ABS_FILE, $CALL_LINE, 'main::calls_throws_string'],
          [$ABS_FILE, $DIE_LINE,  'main::throws_string'],
        ];
    };

    it 'contains no frames of the SDK' => sub {
      eval { throws_string() };
      is_deeply [
        grep {
          join(q{ }, map { $_ // q{} } $_->@{qw(module function)})
            =~ /Sentry::/
        } captured_frames($@)->@*
        ],
        [];
    };

    it 'keeps the original location on rethrow' => sub {
      eval {
        eval { throws_string() };
        die $@;
      };
      my $innermost = captured_frames($@)->[-1];

      is $innermost->{lineno}, $DIE_LINE;
    };

    it
      'keeps the original location on rethrow from a Try::Tiny catch block' =>
      sub {
        eval {
          try { throws_newline() } catch { die $_ };
        };
        my $innermost = captured_frames($@)->[-1];

        is $innermost->{lineno}, $NEWLINE_DIE_LINE;
      };

    it 'reports the latest of two places throwing the same message' => sub {
      eval { throws_newline() };
      eval { die "boom\n" };
      my $other_line = __LINE__ - 1;
      my $innermost  = captured_frames($@)->[-1];

      is $innermost->{lineno}, $other_line;
    };

    # The frames from the one of the eval on: those further out are the
    # test framework's
    my $frames_from = sub ($line, $frames) {
      my @frames
        = map { [$_->@{qw(module function abs_path lineno)}] } $frames->@*;
      shift @frames
        while @frames
        && !($frames[0][2] eq $ABS_FILE && $frames[0][3] == $line);
      return \@frames;
    };

    it "ends the stack where croak was called, without Carp's frames" => sub {
      my $eval_line = __LINE__ + 1;
      eval { calls_croak() };

      is_deeply $frames_from->($eval_line, captured_frames($@)),
        [
          [undef,     'main::__ANON__',    $ABS_FILE, $eval_line],
          [undef,     'main::calls_croak', $ABS_FILE, $CALLS_CROAK_LINE],
          ['My::Lib', 'My::Lib::checks',   $ABS_FILE, $My::Lib::CROAK_LINE],
        ];
    };

    it "ends the stack where confess was called, without Carp's frames" =>
      sub {
        my $eval_line = __LINE__ + 1;
        eval { calls_confess() };

        is_deeply $frames_from->($eval_line, captured_frames($@)),
        [
          [undef,     'main::__ANON__',      $ABS_FILE, $eval_line],
          [undef,     'main::calls_confess', $ABS_FILE, $CALLS_CONFESS_LINE],
          ['My::Lib', 'My::Lib::confesses',  $ABS_FILE, $My::Lib::CONFESS_LINE],
        ];
      };

    it 'prefers the recorded throw to the frames of an unknown class' => sub {
      my $eval_line = __LINE__ + 1;
      eval { calls_throws_parsed([['main', 'other.pl', 3, 'main::f']]) };

      is_deeply $frames_from->($eval_line, captured_frames($@)),
        [
          [undef, 'main::__ANON__',            $ABS_FILE, $eval_line],
          [undef, 'main::calls_throws_parsed', $ABS_FILE, $CALLS_PARSED_LINE],
          [undef, 'main::throws_parsed',       $ABS_FILE, $PARSED_DIE_LINE],
        ];
    };

    # In caller() layout, innermost first: each names the subroutine called
    # there, Sentry the one the line is in
    it 'takes the frames of an unknown class it did not see thrown' => sub {
      Sentry::Internal::Process->reset_for_tests;
      my $exception = My::ParsedTrace->new([
        ['main', 'other.pl', 3, 'main::g'],
        ['main', 'other.pl', 9, 'main::f'],
      ]);

      is_deeply [map { +{ $_->%{qw(module function filename lineno)} } }
          captured_frames($exception)->@*],
        [
          {
            module   => undef,
            function => undef,
            filename => 'other.pl',
            lineno   => 9
          },
          {
            module   => undef,
            function => 'main::f',
            filename => 'other.pl',
            lineno   => 3,
          },
        ];
    };

    it 'keeps the first throw of an object with frames on rethrow' => sub {
      my $eval_line = __LINE__ + 2;
      eval {
        eval { calls_throws_parsed([['main', 'other.pl', 3, 'main::f']]) };
        die $@;
      };

      is_deeply $frames_from->($eval_line, captured_frames($@)),
        [
          [undef, 'main::__ANON__',            $ABS_FILE, $eval_line],
          [undef, 'main::calls_throws_parsed', $ABS_FILE, $CALLS_PARSED_LINE],
          [undef, 'main::throws_parsed',       $ABS_FILE, $PARSED_DIE_LINE],
        ];
    };

    it 'falls back to the capture location without a recorded stack' => sub {
      Sentry::Internal::Process->reset_for_tests;
      my $innermost = captured_frames("unknown\n")->[-1];

      is_deeply [$innermost->@{qw(abs_path lineno function)}],
        [$ABS_FILE, $CAPTURE_LINE, 'main::captured_frames'];
    };
  };

  describe 'messages of registered wrappers' => sub {
    before each => sub { install_handler() };

    # Type, value and the line of the throw of what an event reports
    my $reported = sub ($exception) {
      return [
        map { [$_->type, $_->value, ($_->caller_frames // [[]])->[0][2]] }
          Sentry::Internal::Exception->new(thrown => $exception)->chain
      ];
    };

    it 'are reported as the object they wrap, which stays thrown' => sub {
      my $line = __LINE__ + 2;
      eval {
        wraps(sub { die failure("failed\n") });
      };
      is_deeply [$@, $reported->($@)],
        ["Wrapped: failed\n", [['My::Failure', 'failed', $line]]];
    };

    # Perl appends the place to a message without newline
    it 'are reported as the object they wrap, with the place perl appended' =>
      sub {
        my $line = __LINE__ + 2;
        eval {
          wraps(sub { die failure('failed') });
        };
        is_deeply [$@, $reported->($@)],
        [
          "Wrapped: failed at ${\ __FILE__ } line $WRAPPING_LINE.\n",
          [['My::Failure', 'failed', $line]]
        ];
      };

    # ", <$fh> line N" after reading from a file handle
    it 'are reported as the object they wrap, read from a file' => sub {
      open my $fh, '<', __FILE__ or die $!;
      readline $fh;
      my $line = __LINE__ + 2;
      eval {
        wraps(sub { die failure('failed') });
      };
      close $fh;
      is_deeply [$@, $reported->($@)],
        [
          "Wrapped: failed at ${\ __FILE__ } line $WRAPPING_LINE, <\$fh> line 1.\n",
          [['My::Failure', 'failed', $line]]
        ];
    };

    it 'are reported as the string they wrap' => sub {
      my $line = __LINE__ + 2;
      eval {
        wraps(sub { die "failed\n" });
      };
      is_deeply $reported->($@), [['Error', 'failed', $line]];
    };

    it 'are reported as the innermost of nested wrappers' => sub {
      my $line = __LINE__ + 3;
      eval {
        wraps(sub {
          wraps(sub { die failure("failed\n") });
        });
      };
      is_deeply $reported->($@), [['My::Failure', 'failed', $line]];
    };

    # Mojolicious's makes a Mojo::Exception of the message
    it 'are reported as what they wrap also wrapped by Mojolicious' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      install_handler(do {

        package Mojolicious;    ## no critic (Modules::ProhibitMultiplePackages)
        sub ($thrown) {
          die ref $thrown ? $thrown : Mojo::Exception->new($thrown);
        };
      });
      my $line = __LINE__ + 2;
      eval {
        wraps(sub { die failure("failed\n") });
      };
      is_deeply [ref $@, $reported->($@)],
        ['Mojo::Exception', [['My::Failure', 'failed', $line]]];
    };

    # E.g. an exception an earlier eval left in $@
    it 'are reported as they are if made of another text' => sub {
      eval {
        dies_with_other_text(sub { die failure("failed\n") });
      };
      is_deeply $reported->($@),
        [['Error', 'Wrapped: other', $OTHER_TEXT_LINE]];
    };

    it 'are reported as they are if the exception was not seen thrown' =>
      sub {
        eval {
          wraps(sub { local $SIG{__DIE__}; die failure("failed\n") });
        };
        is_deeply $reported->($@),
        [['Error', 'Wrapped: failed', $WRAPPING_LINE]];
      };

    # Its text may tell of the time or count its calls
    it 'are reported as they are if the text of the object changes' => sub {
      my $calls = 0;
      my $changing
        = My::Failure->new(text => sub { 'call ' . ++$calls . "\n" });
      eval {
        wraps(sub { die $changing });
      };
      is_deeply $reported->($@),
        [['Error', 'Wrapped: call 1', $WRAPPING_LINE]];
    };

    it 'are reported as they are if the text of the object dies' => sub {
      my $calls   = 0;
      my $failing = My::Failure->new(
        text => sub { $calls++ ? die "no text\n" : "failed\n" });
      eval {
        wraps(sub { die $failing });
      };
      is_deeply [$@, $reported->($@)],
        ["Wrapped: failed\n", [['Error', 'Wrapped: failed', $WRAPPING_LINE]]];
    };

    # As the application chose to add its own words
    it 'of other subroutines are reported as they are' => sub {
      eval {
        wraps_unregistered(sub { die failure("failed\n") });
      };
      is_deeply [map { [$_->@[0, 1]] } $reported->($@)->@*],
        [['Error', 'Wrapped: failed']];
    };
  };
};

runtests;
