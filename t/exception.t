use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Carp qw(confess longmess);
use Devel::StackTrace;
use Sentry::Internal::Exception;
use Sentry::Integration::DieHandler;
use Sentry::Integration::TemplateToolkit;
use Sentry::Internal::Stacktrace::Registry;
use Sentry::Client;
use Sentry::Scope;
use Mock::Sentry::Transport::HTTP;

use Exception::Class ('My::Exception::Class');
use Local::Capture            qw(stderr_of);
use Local::Mock               qw(spy);
use POSIX                     ();
use Sentry::Internal::Process ();

# Mojolicious is optional
my $Has_mojolicious = eval { require Mojo::Exception; 1 };

# Template Toolkit is optional
my $Has_template_toolkit = eval { require Template::Exception; 1 };

{

  # Throwable with StackTrace::Auto
  package My::Throwable;
  use Sentry::Internal::Base -base;
  has [qw(message stack_trace)];

  sub throw ($class, $message) {
    die $class->new(message => $message, stack_trace => Devel::StackTrace->new);
  }

  package My::Stringified;
  use overload
    '""'     => sub {"stringified\n\nTrace begun at x line 1\n"},
    fallback => 1;
  sub new { bless {}, shift }

  package My::Plain;
  sub new { bless {}, shift }

  package My::Chained;
  use Sentry::Internal::Base -base;
  has 'message';
  has cause => (is => 'rw');

  package My::Previous;
  use Sentry::Internal::Base -base;
  has [qw(message previous)];

  package My::Framed;
  use Sentry::Internal::Base -base;
  has 'frames';

  package My::FramedAndTraced;
  use Sentry::Internal::Base -base;
  has [qw(frames trace)];

  package My::MojoException;
  our @ISA = ('Mojo::Exception');

  package My::OddIsa;
  sub new { bless {}, shift }
  sub isa { die "no isa\n" }

  package My::Broken::Trace;
  sub new    { bless {}, shift }
  sub frames { die "broken frames\n" }

  package My::Traced;
  use Sentry::Internal::Base -base;
  has 'trace';

  # A hash whose reading has side effects (e.g. I/O)
  package My::TiedHash;
  require Tie::Hash;
  our @ISA     = ('Tie::StdHash');
  our $Fetched = 0;
  sub FETCH ($self, $key) { $Fetched++; $self->{$key} }

  # Classes with adapters, see "adapters"
  package My::Adapted;
  use Sentry::Internal::Base -base;
  has [qw(code frames_seen origin)];
  sub message {'adapted'}

  package My::Adapted::Refined;
  use Sentry::Internal::Base 'My::Adapted';

  package My::Adapted::Broken;
  use Sentry::Internal::Base -base;
  sub message {"broken adapter\n"}
  sub frames  { [['My::App', 'app.pl', 3, 'My::App::go']] }
  sub cause   {"own cause\n"}

  # Names the place of its throw itself, without the final dot (e.g.
  # DBIx::Class::Exception via DBIx::Class::Carp)
  package My::Placed;
  use overload
    '""'     => sub ($self, @) {"placed at $self->{file} line $self->{line}\n"},
    fallback => 1;

  sub throw ($class, $line_offset = 0) {
    my (undef, $file, $line) = caller;
    die bless {
      file        => $file,
      line        => $line + $line_offset,
      stack_trace => Devel::StackTrace->new,
    }, $class;
  }
  sub stack_trace ($self) { $self->{stack_trace} }

  # Counts how often its frames are asked for
  package My::Counted;
  use overload '""' => sub {"counted at x line 3\n"}, fallback => 1;
  our $Frames_asked = 0;
  sub new ($class) { bless {}, $class }

  sub frames ($self) {
    $Frames_asked++;
    return [['main', 'x', 3, 'f']];
  }

  package My::Unprintable;
  use overload '""' => sub { die "no string\n" };
  sub new { bless {}, shift }

  package My::Titled;
  use overload '""' => sub ($self, @) {"Title: $self->{message}"};
  sub new         ($class, $message) { bless { message => $message }, $class }
  sub get_message ($self)            { $self->{message} }

  package My::Untitled;
  use parent -norequire, 'My::Titled';
  sub message ($self) {''}

  package My::Broken;
  sub new     { bless {}, shift }
  sub message { die "broken message\n" }
  sub cause   { die "broken cause\n" }
}

my ($THROW_LINE, $CALL_LINE);

sub inner_throw ($class) { $THROW_LINE = __LINE__; $class->throw('thrown') }
sub outer_throw ($class) { $CALL_LINE  = __LINE__; inner_throw($class) }

sub thrown ($code) {
  eval { $code->(); 1 } and die 'did not throw';
  return Sentry::Internal::Exception->new(thrown => $@);
}

# [line, called subroutine] of the two innermost frames
sub innermost_frames ($exception) {
  return [map { [$_->[2], $_->[3]] } $exception->caller_frames->@[0, 1]];
}

# All a Sentry::Internal::Exception tells of an exception, its cause included
sub described ($exception) {
  my $cause = $exception->cause;
  return {
    type    => $exception->type,
    module  => $exception->module,
    value   => $exception->value,
    message => $exception->message,
    frames  => $exception->caller_frames,
    source  => $exception->source,
    cause   => $cause && described($cause),
  };
}

sub summary (@chain) {
  return [map { [$_->value, $_->source] } @chain];
}

describe 'Sentry::Internal::Exception' => sub {
  describe 'type, module and value' => sub {
    it 'of a string' => sub {
      my $exception
        = Sentry::Internal::Exception->new(thrown => "boom at x line 1.\n");
      is_deeply [$exception->type, $exception->module, $exception->value],
        ['Error', undef, 'boom'];
    };

    # The place is in the frames; it would make the title differ per line
    describe 'without the place perl appends' => sub {
      for my $case (
        ['a file',                "boom at /x/y.pm line 12.\n",     'boom'],
        ['a die without message', "Died at x line 1.\n",            'Died'],
        ['an eval string',        "boom at (eval 12) line 1.\n",    'boom'],
        ['a Mojo template', "boom at template x.html.ep line 3.\n", 'boom'],
        [
          'a file handle line',
          "read failed at x line 2, <STDIN> line 5.\n",
          'read failed'
        ],
        [
          'a file handle chunk',
          "read failed at x line 2, <\$fh> chunk 7.\n",
          'read failed'
        ],
        [
          'the last " at "',
          "failed at step 3 at x line 1.\n",
          'failed at step 3'
        ],
        [
          'the last line only',
          "first at x line 1.\nsecond at y line 2.\n",
          "first at x line 1.\nsecond"
        ],
        [
          'a propagated exception',
          "boom at x line 1.\n\t...propagated at y line 2.\n", 'boom'
        ],
        # Code generated with a "#line" directive naming its declaration
        [
          'a file naming the declaration of generated code',
          "boom at accessor My::C::num (defined at lib/My/C.pm line 5) line 4.\n",
          'boom'
        ],
        [
          'a file naming the declaration of a delegation',
          "boom at inline delegation in My::C for a->b (attribute declared in lib/My/C.pm at line 4) line 3.\n",
          'boom'
        ],
        [
          'a file in parentheses naming the declaration',
          "boom at accessor My::C::num (defined at (eval 12) line 5) line 4.\n",
          'boom'
        ],
        [
          'parentheses before the place',
          "failed at step (3 at most) at x line 1.\n",
          'failed at step (3 at most)'
        ],
        [
          'a file with an unmatched parenthesis',
          "failed at step 3 at x) line 1.\n",
          'failed at step 3'
        ],
        ['no place', "boom at home\n", 'boom at home'],
        [
          'a place of the application without dot',
          "parse error at config.ini line 12\n",
          'parse error at config.ini line 12'
        ],
        [
          'a place inside',
          "boom at x line 1. Retrying\n",
          'boom at x line 1. Retrying'
        ],
        ['nothing but a place', " at x line 1.\n", ' at x line 1.'],
      ) {
        my ($name, $thrown, $value) = $case->@*;
        it "of $name" => sub {
          is(Sentry::Internal::Exception->new(thrown => $thrown)->value,
            $value);
        };
      }

      it 'of a message method' => sub {
        my $exception = My::Chained->new(message => "chained at x line 1.\n");
        is(Sentry::Internal::Exception->new(thrown => $exception)->value,
          'chained');
      };
    };

    # Text of the application may end like a place, too: only one of the
    # stack it was thrown with is known to be the place
    describe 'without a place without dot of its frames' => sub {
      before each => sub { Sentry::Internal::Process->reset_for_tests };

      # The value of the string thrown with the frames
      my $value_of = sub ($thrown, $frames) {
        Sentry::Internal::Stacktrace::Registry->record($thrown, $frames)
          if $frames;
        return Sentry::Internal::Exception->new(thrown => $thrown)->value;
      };

      it 'of the innermost frame' => sub {
        is $value_of->("denied at x line 3\n", [['main', 'x', 3, 'f']]),
          'denied';
      };

      it 'of an outer frame' => sub {
        is $value_of->(
          "denied at x line 3\n",
          [['main', 'y', 9, 'g'], ['main', 'x', 3, 'f']]
          ),
          'denied';
      };

      it 'of a frame, after reading from a file handle' => sub {
        is $value_of->(
          "read failed at x line 3, <STDIN> line 5\n",
          [['main', 'x', 3, 'f']]
          ),
          'read failed';
      };

      it 'but not of another line' => sub {
        is $value_of->("denied at x line 3\n", [['main', 'x', 4, 'f']]),
          'denied at x line 3';
      };

      it 'but not of another file' => sub {
        is $value_of->("denied at x line 3\n", [['main', 'y', 3, 'f']]),
          'denied at x line 3';
      };

      it 'but not without frames' => sub {
        is $value_of->("denied at x line 3\n", undef), 'denied at x line 3';
      };

      # Finding them runs foreign code
      it 'asking for the frames once' => sub {
        local $My::Counted::Frames_asked = 0;
        my $exception
          = Sentry::Internal::Exception->new(thrown => My::Counted->new);
        is_deeply [
          $exception->value, $exception->caller_frames,
          $My::Counted::Frames_asked
          ],
          ['counted', [['main', 'x', 3, 'f']], 1];
      };

      it 'of an object naming the place of its throw' => sub {
        my $line      = __LINE__ + 1;
        my $exception = thrown(sub { My::Placed->throw });
        is_deeply [$exception->value, $exception->message],
          ['placed', "placed at ${\ __FILE__} line $line"];
      };

      it 'of an object naming a place it was not thrown at' => sub {
        my $line      = __LINE__ + 1;
        my $exception = thrown(sub { My::Placed->throw(1) });
        my $message   = "placed at ${\ __FILE__} line ${\ ($line + 1)}";
        is_deeply [$exception->value, $exception->message],
          [$message, $message];
      };
    };

    # The stack is in the frames, its arguments differ per call
    it 'of a Carp::confess string' => sub {
      my $exception = thrown(sub { confess('confessed') });
      is $exception->value, 'confessed';
    };

    it 'of a message containing a Carp::longmess' => sub {
      my $message = 'outer' . longmess('inner') . "after\n";
      my $value   = Sentry::Internal::Exception->new(thrown => $message)->value;
      is $value =~ s/ at \S+ line \d+\./ at FILE line N./r,
        "outerinner at FILE line N.\nafter";
    };

    it 'of an exception with a message method' => sub {
      my $exception = thrown(sub { My::Exception::Class->throw('ec') });
      is_deeply [$exception->type, $exception->module, $exception->value],
        ['My::Exception::Class', 'My::Exception::Class', 'ec'];
    };

    it 'of a Mojo::Exception, without its source context' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      my $exception = Sentry::Internal::Exception->new(
        thrown => Mojo::Exception->new("mojo at x line 1.\n")->inspect);
      is $exception->value, 'mojo';
    };

    it 'of an object stringifying with a stack trace' => sub {
      my $exception
        = Sentry::Internal::Exception->new(thrown => My::Stringified->new);
      is $exception->value, 'stringified';
    };

    it 'of a message containing a Devel::StackTrace' => sub {
      my $message = "failed\nTrace begun at x line 1\n"
        . "main::f(1) called at x line 2\nmain::g called at y line 3\n";
      is(Sentry::Internal::Exception->new(thrown => $message)->value,
        'failed');
    };

    it 'keeps lines that only look like calls' => sub {
      my $message = "called at x line 1\n\tno call\nTrace begun at x line 1\n"
        . "main::f called at x line 2\nafter";
      is(Sentry::Internal::Exception->new(thrown => $message)->value,
        "called at x line 1\n\tno call\nafter");
    };

    describe 'of hostile messages' => sub {
      my $max = 65_536;    # characters taken of a message

      it 'cuts them' => sub {
        my $value
          = Sentry::Internal::Exception->new(thrown => 'x' x ($max + 1))->value;
        is $value, 'x' x $max;
      };

      # Took minutes with backtracking regexes; linear work takes milliseconds
      it 'strips stack traces in linear time' => sub {
        my $n = 100_000;
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm 5;
        my @values
          = map { Sentry::Internal::Exception->new(thrown => $_)->value } (
            "\t" . (' called at x' x $n),
            "\t" . (' called at x line ' x $n) . "x\n",
            'Trace begun at ' . (' line 1 called at' x $n),
            "a" . (" \n" x $n),
          );
        alarm 0;
        is_deeply [map {length} @values], [$max, $max, $max, 1];
      };
    };

    it 'of an object without message' => sub {
      my $object = My::Plain->new;
      is_deeply [Sentry::Internal::Exception->new(thrown => $object)->value],
        ["$object"];
    };

    it 'of an object with a get_message method' => sub {
      is_deeply [
        map {
          my $exception
            = Sentry::Internal::Exception->new(thrown => $_->new('gone'));
          [$exception->value, $exception->message]
        } qw(My::Titled My::Untitled)
        ],
        [['gone', 'gone'], ['gone', 'gone']];
    };

    it 'of an object whose message method dies' => sub {
      my $object = My::Broken->new;
      is_deeply [Sentry::Internal::Exception->new(thrown => $object)->value],
        ["$object"];
    };

    it 'of an unblessed reference, scrubbed and limited in depth' => sub {
      my $exception = Sentry::Internal::Exception->new(
        thrown => {
          code     => 42,
          password => 'secret',
          object   => My::Plain->new,
          deep     => { a => { token => 'x', b => { c => 1 } } },
        }
      );

      is_deeply [$exception->type, $exception->module, $exception->value],
        ['HASH', undef, <<'DUMP'];
{
  "code" => 42,
  "deep" => {
    "a" => {
      "b" => "HASH(...)",
      "token" => "[Filtered]"
    }
  },
  "object" => "My::Plain(...)",
  "password" => "[Filtered]"
}
DUMP
    };

    it 'of an unblessed reference, limited in breadth' => sub {
      my $exception = Sentry::Internal::Exception->new(
        thrown => {
          (map { (sprintf('key%02d', $_) => $_) } 1 .. 25),
          list => [1 .. 25],
        }
      );

      is_deeply [$exception->value], [
        join "
", '{', '  "..." => "[MaxProperties ~]",',
        (map { sprintf '  "key%02d" => %d,', $_, $_ } 1 .. 19),
        '  "key20" => 20', "}
",
      ];
    };

    it 'of an unblessed reference, limited in the length of lists' => sub {
      my $exception = Sentry::Internal::Exception->new(thrown => [[1 .. 25]]);

      is_deeply [$exception->value], [
        join "
", '[', '  [', (map {"    $_,"} 1 .. 20), '    "[MaxProperties ~]"', '  ]', "]
",
      ];
    };

    it 'of an unblessed reference, without reading tied containers' => sub {
      tie my %tied, 'My::TiedHash';
      %tied = (password => 'secret', code => 42);
      local $My::TiedHash::Fetched = 0;
      my @values
        = map { Sentry::Internal::Exception->new(thrown => $_)->value }
        { nested => \%tied }, \%tied;

      is_deeply [@values, $My::TiedHash::Fetched],
        [qq({\n  "nested" => "HASH(tied)"\n}\n), qq("HASH(tied)"\n), 0];
    };

    it 'of an unblessed reference, dumped once for value and message' => sub {
      my $dumps = spy('Data::Dumper', 'new');
      my $exception
        = Sentry::Internal::Exception->new(thrown => { code => 42 });

      is_deeply [$exception->value, $exception->message, $dumps->calls],
        [(qq({\n  "code" => 42\n}\n)) x 2,
          [['Data::Dumper', [{ code => 42 }]]]];
    };

    it 'of a cyclic unblessed reference' => sub {
      my $cyclic = { name => 'cyclic' };
      $cyclic->{self} = $cyclic;

      like(Sentry::Internal::Exception->new(thrown => $cyclic)->value,
        qr/"self" => "HASH\(...\)"/);
    };
  };

  describe 'caller_frames()' => sub {
    it 'of a Mojo::Exception' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      my $exception = thrown(sub { outer_throw('Mojo::Exception') });
      my @frames    = $exception->caller_frames->@*;

      ok scalar
        grep { $_->[2] == $CALL_LINE && $_->[3] eq 'main::inner_throw' }
        @frames;
    };

    it 'of an Exception::Class exception' => sub {
      my $exception = thrown(sub { outer_throw('My::Exception::Class') });
      is_deeply innermost_frames($exception),
        [
          [$THROW_LINE, 'Exception::Class::Base::throw'],
          [$CALL_LINE,  'main::inner_throw'],
        ];
    };

    # Stack traces leave out the frames of eval blocks, but not of eval strings
    it 'tells eval blocks from eval strings in a Devel::StackTrace' => sub {
      my $exception = thrown(sub {
        eval q{outer_throw('My::Throwable'); 1} or die $@;
      });

      # The eval string, then the eval block of thrown()
      my @evals = grep {
        $_->[Sentry::Internal::Stacktrace::CALLER_SUBROUTINE] eq '(eval)'
      } $exception->caller_frames->@*;
      is_deeply [map { $_->[Sentry::Internal::Stacktrace::CALLER_EVALTEXT] }
          @evals[0, 1]], [q{outer_throw('My::Throwable'); 1}, undef];
    };

    it 'of a Throwable exception' => sub {
      my $exception = thrown(sub { outer_throw('My::Throwable') });
      is_deeply innermost_frames($exception)->[1],
        [$THROW_LINE, 'My::Throwable::throw'];
    };

    it 'of a string recorded by the DieHandler integration' => sub {
      Sentry::Internal::Process->reset_for_tests;
      Sentry::Internal::Stacktrace::Registry->record("recorded\n",
        [['main', 'x', 1, 'f']]);

      is_deeply(
        Sentry::Internal::Exception->new(thrown => "recorded\n")
          ->caller_frames,
        [['main', 'x', 1, 'f']]
      );
    };

    describe 'of an object with a frames method and a recorded throw' => sub {
      my $recorded = [['main', 'thrown.pl', 7, 'main::fail']];

      # The SDK saw the die; the method of a class it knows nothing about
      # may rebuild the stack from text and miss the place it was thrown
      it 'are the recorded frames for an unknown class' => sub {
        Sentry::Internal::Process->reset_for_tests;
        my $framed
          = My::Framed->new(frames => [['main', 'other.pl', 3, 'f']]);
        Sentry::Internal::Stacktrace::Registry->record($framed, $recorded);

        is_deeply(
          Sentry::Internal::Exception->new(thrown => $framed)->caller_frames,
          $recorded
        );
      };

      # Mojo::Exception's frames name the lines of templates, which the
      # recorded frames only know as the renderer's
      it 'are its own for a Mojo::Exception' => sub {
        return pass 'needs Mojolicious' unless $Has_mojolicious;
        Sentry::Internal::Process->reset_for_tests;
        my $mojo = Mojo::Exception->new('traced')->trace;
        Sentry::Internal::Stacktrace::Registry->record($mojo, $recorded);

        is_deeply(
          Sentry::Internal::Exception->new(thrown => $mojo)->caller_frames,
          $mojo->frames);
      };

      describe 'of a thrown Mojo::Exception' => sub {
        my $die_site
          = ['Mojo::Exception', 'Mojo/Exception.pm', 52, 'main::__ANON__'];
        my $throw_site = ['main', 'app.pl', 3, 'Mojo::Exception::throw'];
        my $call_site  = ['main', 'app.pl', 9, 'main::fail'];
        my $subclass_die_site
          = ['My::MojoException', 'My/MojoException.pm', 5, 'main::__ANON__'];

        # Mojolicious up to 8.18 traced from the caller of the throwing
        # subroutine on
        it 'add the recorded throw its own miss' => sub {
          return pass 'needs Mojolicious' unless $Has_mojolicious;
          Sentry::Internal::Process->reset_for_tests;
          my $mojo = Mojo::Exception->new('thrown')->frames([[@$call_site]]);
          Sentry::Internal::Stacktrace::Registry->record($mojo,
            [$die_site, $throw_site, $call_site]);

          is_deeply(
            Sentry::Internal::Exception->new(thrown => $mojo)->caller_frames,
            [$throw_site, $call_site]
          );
        };

        it 'are its own if they start at the throw' => sub {
          return pass 'needs Mojolicious' unless $Has_mojolicious;
          Sentry::Internal::Process->reset_for_tests;
          my $mojo = Mojo::Exception->new('thrown')
            ->frames([[@$throw_site], [@$call_site]]);
          Sentry::Internal::Stacktrace::Registry->record($mojo,
            [$die_site, $throw_site, $call_site]);

          is_deeply(
            Sentry::Internal::Exception->new(thrown => $mojo)->caller_frames,
            [$throw_site, $call_site]
          );
        };

        # Rethrown with die: the recorded frames start at the die
        it 'are its own if recorded where it was rethrown' => sub {
          return pass 'needs Mojolicious' unless $Has_mojolicious;
          Sentry::Internal::Process->reset_for_tests;
          my $mojo = Mojo::Exception->new('thrown')->frames([[@$call_site]]);
          Sentry::Internal::Stacktrace::Registry->record($mojo,
            [['main', 'app.pl', 3, 'main::__ANON__'], $call_site]);

          is_deeply(
            Sentry::Internal::Exception->new(thrown => $mojo)->caller_frames,
            [$call_site]
          );
        };

        # A subclass throwing as Mojolicious did
        it 'leave out the code of its class' => sub {
          return pass 'needs Mojolicious' unless $Has_mojolicious;
          Sentry::Internal::Process->reset_for_tests;
          my $mojo
            = My::MojoException->new('thrown')->frames([[@$call_site]]);
          Sentry::Internal::Stacktrace::Registry->record($mojo,
            [$subclass_die_site, $throw_site, $call_site]);

          is_deeply(
            Sentry::Internal::Exception->new(thrown => $mojo)->caller_frames,
            [$throw_site, $call_site]
          );
        };
      };

      it 'are the recorded frames if its stack trace has none' => sub {
        Sentry::Internal::Process->reset_for_tests;
        my $both = My::FramedAndTraced->new(
          frames => [['main', 'other.pl', 3, 'f']],
          trace  => My::Broken::Trace->new,
        );
        Sentry::Internal::Stacktrace::Registry->record($both, $recorded);

        is_deeply(
          Sentry::Internal::Exception->new(thrown => $both)->caller_frames,
          $recorded);
      };
    };

    describe 'of an object with a frames method not seen thrown' => sub {
      before each => sub { Sentry::Internal::Process->reset_for_tests };

      it 'are those of the method' => sub {
        my $framed
          = My::Framed->new(frames => [['main', 'other.pl', 3, 'f']]);
        is_deeply(
          Sentry::Internal::Exception->new(thrown => $framed)->caller_frames,
          [['main', 'other.pl', 3, 'f']]
        );
      };

      it 'are those of the method if its stack trace has none' => sub {
        my $both = My::FramedAndTraced->new(
          frames => [['main', 'other.pl', 3, 'f']],
          trace  => My::Broken::Trace->new,
        );
        is_deeply(
          Sentry::Internal::Exception->new(thrown => $both)->caller_frames,
          [['main', 'other.pl', 3, 'f']]);
      };

      it 'are undef if the method dies' => sub {
        is(
          Sentry::Internal::Exception->new(thrown => My::Broken::Trace->new)
            ->caller_frames,
          undef
        );
      };
    };

    it 'survives an isa method that dies' => sub {
      Sentry::Internal::Process->reset_for_tests;
      my $odd = My::OddIsa->new;
      Sentry::Internal::Stacktrace::Registry->record($odd,
        [['main', 'x', 1, 'f']]);
      is_deeply(
        Sentry::Internal::Exception->new(thrown => $odd)->caller_frames,
        [['main', 'x', 1, 'f']]);
    };

    it 'is undef if unknown' => sub {
      Sentry::Internal::Process->reset_for_tests;
      is_deeply [
        map { Sentry::Internal::Exception->new(thrown => $_)->caller_frames }
          "unknown\n",
        { code => 1 },
        My::Plain->new,
        $Has_mojolicious ? Mojo::Exception->new('not traced') : (),
        ],
        [undef, undef, undef, $Has_mojolicious ? undef : ()];
    };

    it 'leaves out incomplete foreign frames' => sub {
      my $framed
        = My::Framed->new(frames =>
          [['main'], 'string', ['main', 'f.pm', 'x'], ['main', 'f.pm', 3, 'f']]
        );
      is_deeply [
        map { Sentry::Internal::Exception->new(thrown => $_)->caller_frames }
          $framed,
        My::Traced->new(trace => My::Broken::Trace->new)
        ],
        [[['main', 'f.pm', 3, 'f']], undef];
    };

    it 'does not trace an untraced Mojo::Exception' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      my $mojo = Mojo::Exception->new('not traced');
      Sentry::Internal::Exception->new(thrown => $mojo)->caller_frames;
      is_deeply $mojo->frames, [];
    };
  };

  describe 'is_reported()' => sub {
    my $registry = 'Sentry::Internal::Stacktrace::Registry';
    my $reported = sub ($thrown) {
      Sentry::Internal::Exception->new(thrown => $thrown)->is_reported;
    };

    before each => sub { Sentry::Internal::Process->reset_for_tests };

    it 'of an object, by identity' => sub {
      my $captured = My::Plain->new;
      $registry->mark_reported($captured);

      is_deeply [map { $reported->($_) } $captured, My::Plain->new],
        [!!1, !!0];
    };

    # The die handler records every throw: a new one starts unreported
    it 'of a string, for its recorded throw only' => sub {
      $registry->mark_reported("unseen\n");
      $registry->record("seen\n", [['main', 'x', 1, 'f']]);
      $registry->mark_reported("seen\n");
      my @before = map { $reported->($_) } "unseen\n", "seen\n";
      $registry->record("seen\n", [['main', 'y', 2, 'g']]);

      is_deeply [@before, $reported->("seen\n")], [!!0, !!1, !!0];
    };

    it 'of the string a Mojo::Exception wraps' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      $registry->record("wrapped\n", [['main', 'x', 1, 'f']]);
      $registry->mark_reported("wrapped\n");
      my $wrapper = Mojo::Exception->new("wrapped\n");
      $registry->record_wrapping($wrapper, "wrapped\n");

      is_deeply [$reported->($wrapper), $reported->(Mojo::Exception->new)],
        [!!1, !!0];
    };

    it 'in the isolation scope the client captured it in' => sub {
      my $captured = My::Plain->new;
      my $client
        = Sentry::Client->new(transport => Mock::Sentry::Transport::HTTP->new);
      my $scope;
      Sentry::Scope->with_isolation_scope(sub ($isolation) {
        $scope = $isolation;
        $client->capture_exception($captured);
      });
      my $exception = Sentry::Internal::Exception->new(thrown => $captured);

      is_deeply [
        map { $exception->is_reported($_) } $scope,
        Sentry::Scope->get_isolation_scope
        ],
        [!!1, !!0];
    };

    # E.g. an object kept in a constant, captured once per request
    it 'in a unit, if one is given' => sub {
      my $captured = My::Plain->new;
      my ($unit, $other) = ([], []);
      $registry->mark_reported($captured, $unit);
      my $exception = Sentry::Internal::Exception->new(thrown => $captured);

      is_deeply [map { $exception->is_reported($_) } undef, $unit, $other],
        [!!1, !!1, !!0];
    };
  };

  describe 'adapters' => sub {
    Sentry::Internal::Exception->register_adapter(
      'My::Adapted',
      type =>
        sub ($exception) { 'Adapted[' . $exception->reported->code . ']' },
      value  => sub ($exception) { 'value of ' . $exception->message },
      frames => sub ($exception) { $exception->reported->frames_seen },
      cause  => sub ($exception) { ($exception->reported->origin, 'origin') },
    );
    Sentry::Internal::Exception->register_adapter('My::Adapted::Refined',
      type => sub ($exception) {'Refined'});
    Sentry::Internal::Exception->register_adapter(
      'My::Adapted::Broken',
      type   => sub ($) { die "broken type\n" },
      value  => sub ($) { die "broken value\n" },
      frames => sub ($) { die "broken frames\n" },
      cause  => sub ($) { die "broken cause\n" },
    );

    before each => sub { Sentry::Internal::Process->reset_for_tests };

    it 'describe type, value, frames and cause of a class' => sub {
      my $adapted = My::Adapted->new(
        code        => 42,
        frames_seen => [['My::App', 'app.pl', 7, 'My::App::run']],
        origin      => "root cause\n",
      );
      is_deeply described(Sentry::Internal::Exception->new(
        thrown => $adapted)),
        {
          type    => 'Adapted[42]',
          module  => 'My::Adapted',
          value   => 'value of adapted',
          message => 'adapted',
          frames  => [['My::App', 'app.pl', 7, 'My::App::run']],
          source  => undef,
          cause   => {
            type    => 'Error',
            module  => undef,
            value   => 'root cause',
            message => 'root cause',
            frames  => undef,
            source  => 'origin',
            cause   => undef,
          },
        };
    };

    it 'of a subclass refine only what they define' => sub {
      my $refined = My::Adapted::Refined->new(code => 1, frames_seen => []);
      Sentry::Internal::Stacktrace::Registry->record($refined,
        [['main', 'x', 1, 'f']]);
      is_deeply described(
        Sentry::Internal::Exception->new(thrown => $refined)), {
        type    => 'Refined',
        module  => 'My::Adapted::Refined',
        value   => 'value of adapted',
        message => 'adapted',

        # The parent's adapter knows none: where the die handler saw it
        frames => [['main', 'x', 1, 'f']],
        source => undef,
        cause  => undef,
        };
    };

    # The SDK asks the object as it would without adapter
    it 'that die count as knowing nothing' => sub {
      my $described;
      stderr_of {
        $described = described(Sentry::Internal::Exception->new(
          thrown => My::Adapted::Broken->new
        ));
      };

      is_deeply $described,
        {
          type    => 'My::Adapted::Broken',
          module  => 'My::Adapted::Broken',
          value   => 'broken adapter',
          message => 'broken adapter',
          frames  => [['My::App', 'app.pl', 3, 'My::App::go']],
          source  => undef,
          cause   => {
            type    => 'Error',
            module  => undef,
            value   => 'own cause',
            message => 'own cause',
            frames  => undef,
            source  => 'cause',
            cause   => undef,
          },
        };
    };

    it 'that die are logged' => sub {
      Sentry::Internal::Exception->register_adapter('My::Adapted::Failing',
        type => sub ($) { die "broken type\n" });
      my $type;
      my $stderr = stderr_of {
        $type = Sentry::Internal::Exception->new(
          thrown => bless {},
          'My::Adapted::Failing'
        )->type;
      };

      is_deeply [$type, $stderr],
        [
          'My::Adapted::Failing',
          '[Sentry::Exception] ERROR: The type hook of the exception '
          . "adapter of My::Adapted::Failing failed: broken type\n"
        ];
    };

    it 'that die with what cannot be printed are logged as well' => sub {
      Sentry::Internal::Exception->register_adapter(
        'My::Adapted::Unprintable',
        type => sub ($) { die My::Unprintable->new });
      my $type;
      my $stderr = stderr_of {
        $type = Sentry::Internal::Exception->new(
          thrown => bless {},
          'My::Adapted::Unprintable'
        )->type;
      };

      is_deeply [$type, $stderr =~ /failed: My::Unprintable=HASH\(0x\w+\)$/],
        ['My::Adapted::Unprintable', 1];
    };

    # Its answer is one reference: a hook answering a list in list context
    # must not have its first frame taken for all
    it 'are asked for frames in scalar context' => sub {
      my @frames = (['A', 'a.pl', 1, 'A::a'], ['B', 'b.pl', 2, 'B::b']);
      Sentry::Internal::Exception->register_adapter('My::Adapted::Contextual',
        frames => sub ($) { wantarray ? @frames : [@frames] });

      my $exception = Sentry::Internal::Exception->new(
        thrown => bless {},
        'My::Adapted::Contextual'
      );

      is_deeply $exception->caller_frames, \@frames;
    };

    it 'registered again keep the hooks not given' => sub {
      Sentry::Internal::Exception->register_adapter('My::Adapted::Again',
        type => sub ($) {'Again'});
      Sentry::Internal::Exception->register_adapter('My::Adapted::Again',
        value => sub ($) {'again'});
      my $exception = Sentry::Internal::Exception->new(
        thrown => bless {},
        'My::Adapted::Again'
      );
      is_deeply [$exception->type, $exception->value], ['Again', 'again'];
    };

    it 'of the SDK: autodie' => sub {
      my $line      = __LINE__ + 2;
      my $exception = thrown(sub {
        eval q{use autodie; open my $fh, '<', '/nonexistent/x'; 1} or die $@;
      });
      my $not_found = do { local $! = POSIX::ENOENT(); "$!" };
      my $value     = "Can't open '/nonexistent/x' for reading: '$not_found'";
      is_deeply described($exception),
        {
          type    => 'autodie::exception',
          module  => 'autodie::exception',
          value   => $value,
          message => "$value at ${\ __FILE__} line $line",
          frames  => undef,
          source  => undef,
          cause   => undef,
        };
    };

    it 'of the SDK: Template Toolkit' => sub {
      return pass 'needs Template Toolkit' unless $Has_template_toolkit;
      my %described = map {
        my $exception = Sentry::Internal::Exception->new(thrown => $_);
        (scalar $_->type => described($exception))
        } Template::Exception->new('file', 'x.tt: not found'),
        Template::Exception->new("not\na type", 'odd');
      is_deeply \%described,
        {
          file => {
            type    => 'Template::Exception[file]',
            module  => 'Template::Exception',
            value   => 'file error - x.tt: not found',
            message => 'file error - x.tt: not found',
            frames  => undef,
            source  => undef,
            cause   => undef,
          },
          "not\na type" => {
            type    => 'Template::Exception',
            module  => 'Template::Exception',
            value   => "not\na type error - odd",
            message => "not\na type error - odd",
            frames  => undef,
            source  => undef,
            cause   => undef,
          },
        };
    };

    it 'are checked when registered' => sub {
      my @errors = map {
        my @arguments = $_->@*;
        eval { Sentry::Internal::Exception->register_adapter(@arguments); 1 };
        $@ =~ s/ at .*//sr;
        } [undef, type => sub {1}], ['My::X', typo => sub {1}],
        ['My::X', type => 'Error'], ['My::X'];
      is_deeply \@errors,
        [
          'register_adapter needs a class name',
          'Unknown hook typo of the adapter of My::X',
          'The hook type of the adapter of My::X is no code reference',
          'The adapter of My::X has no hooks',
        ];
    };
  };

  describe 'chain()' => sub {

    it 'follows cause and previous, most recent first' => sub {
      my $root = My::Chained->new(message => 'root');
      my $middle
        = My::Previous->new(message => 'middle', previous => "string cause\n");
      my $top = My::Chained->new(
        message => 'top',
        cause   => My::Previous->new(message => 'middle', previous => $root)
      );

      is_deeply summary(
        Sentry::Internal::Exception->new(thrown => $top)->chain),
        [['top', undef], ['middle', 'cause'], ['root', 'previous']];
      is_deeply summary(
        Sentry::Internal::Exception->new(thrown => $middle)->chain),
        [['middle', undef], ['string cause', 'previous']];
    };

    it 'stops at cycles' => sub {
      my $first  = My::Chained->new(message => 'first');
      my $second = My::Chained->new(message => 'second', cause => $first);
      $first->cause($second);

      is_deeply summary(
        Sentry::Internal::Exception->new(thrown => $first)->chain),
        [['first', undef], ['second', 'cause']];
    };

    it 'is limited in length' => sub {
      my $exception = My::Chained->new(message => 0);
      $exception = My::Chained->new(message => $_, cause => $exception)
        for 1 .. 9;

      is_deeply [map { $_->value }
          Sentry::Internal::Exception->new(thrown => $exception)->chain],
        [9, 8, 7, 6, 5];
    };

    it 'ignores failing accessors' => sub {
      is_deeply [
        map { $_->thrown }
          Sentry::Internal::Exception->new(thrown => "boom\n")->chain,
        Sentry::Internal::Exception->new(thrown => My::Broken->new)->chain
        ],
        ["boom\n", My::Broken->new];
    };
  };
};

runtests;
