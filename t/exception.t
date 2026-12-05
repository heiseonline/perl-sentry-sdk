use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Carp qw(confess longmess);
use Devel::StackTrace;
use Sentry::Exception;
use Sentry::Stacktrace::Registry;

use Exception::Class ('My::Exception::Class');
use Local::LinearTime qw(linear_ok);
use POSIX             ();

# Mojolicious is optional
my $Has_mojolicious = eval { require Mojo::Exception; 1 };

# Template Toolkit is optional
my $Has_template_toolkit = eval { require Template::Exception; 1 };

{

  # Throwable with StackTrace::Auto
  package My::Throwable;
  use Sentry::Base -base;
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
  use Sentry::Base -base;
  has [qw(message cause)];

  package My::Previous;
  use Sentry::Base -base;
  has [qw(message previous)];

  package My::Framed;
  use Sentry::Base -base;
  has 'frames';

  package My::Broken::Trace;
  sub new    { bless {}, shift }
  sub frames { die "broken frames\n" }

  package My::Traced;
  use Sentry::Base -base;
  has 'trace';

  # A hash whose reading has side effects (e.g. I/O)
  package My::TiedHash;
  require Tie::Hash;
  our @ISA     = ('Tie::StdHash');
  our $Fetched = 0;
  sub FETCH ($self, $key) { $Fetched++; $self->{$key} }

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
  return Sentry::Exception->new(thrown => $@);
}

# [line, called subroutine] of the two innermost frames
sub innermost_frames ($exception) {
  return [map { [$_->[2], $_->[3]] } $exception->caller_frames->@[0, 1]];
}

sub summary (@chain) {
  return [map { [$_->value, $_->source] } @chain];
}

describe 'Sentry::Exception' => sub {
  describe 'type, module and value' => sub {
    it 'of a string' => sub {
      my $exception = Sentry::Exception->new(thrown => "boom at x line 1.\n");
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
          is(Sentry::Exception->new(thrown => $thrown)->value, $value);
        };
      }

      # autodie's exceptions name it without the final dot
      it 'of an autodie exception' => sub {
        my $exception = thrown(sub {
          eval q{use autodie; open my $fh, '<', '/nonexistent/x'; 1}
            or die $@;
        });
        my $not_found = do { local $! = POSIX::ENOENT(); "$!" };
        is_deeply [$exception->type, $exception->value],
          [
            'autodie::exception',
            "Can't open '/nonexistent/x' for reading: '$not_found'"
          ];
      };

      it 'of a message method' => sub {
        my $exception = My::Chained->new(message => "chained at x line 1.\n");
        is(Sentry::Exception->new(thrown => $exception)->value, 'chained');
      };

      it 'in linear time' => sub {
        for my $message_of (
          sub ($size) { ' at' x $size . ' line 1' x $size . ".\n" },
          sub ($size) { 'x' x $size . " line 1.\n" },
        ) {
          linear_ok(
            sub ($size) {
              my $message = $message_of->($size);
              sub { Sentry::Exception->new(thrown => $message)->value }
            },
            4096,
            'linear'
          );
        }
      };
    };

    # The stack is in the frames, its arguments differ per call
    it 'of a Carp::confess string' => sub {
      my $exception = thrown(sub { confess('confessed') });
      is $exception->value, 'confessed';
    };

    it 'of a message containing a Carp::longmess' => sub {
      my $message = 'outer' . longmess('inner') . "after\n";
      my $value   = Sentry::Exception->new(thrown => $message)->value;
      is $value =~ s/ at \S+ line \d+\./ at FILE line N./r,
        "outerinner at FILE line N.\nafter";
    };

    it 'of an exception with a message method' => sub {
      my $exception = thrown(sub { My::Exception::Class->throw('ec') });
      is_deeply [$exception->type, $exception->module, $exception->value],
        ['My::Exception::Class', 'My::Exception::Class', 'ec'];
    };

    # One class for all of Template Toolkit's exceptions: its type tells a
    # missing template from a syntax error
    it 'of a Template::Exception, with its type' => sub {
      return pass 'needs Template Toolkit' unless $Has_template_toolkit;
      my $exception = Sentry::Exception->new(
        thrown => Template::Exception->new('file', 'x.tt: not found'));
      is_deeply [$exception->type, $exception->module, $exception->value],
        [
          'Template::Exception[file]', 'Template::Exception',
          'file error - x.tt: not found'
        ];
    };

    it 'of a Mojo::Exception, without its source context' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      my $exception = Sentry::Exception->new(
        thrown => Mojo::Exception->new("mojo at x line 1.\n")->inspect);
      is $exception->value, 'mojo';
    };

    it 'of an object stringifying with a stack trace' => sub {
      my $exception = Sentry::Exception->new(thrown => My::Stringified->new);
      is $exception->value, 'stringified';
    };

    it 'of a message containing a Devel::StackTrace' => sub {
      my $message = "failed\nTrace begun at x line 1\n"
        . "main::f(1) called at x line 2\nmain::g called at y line 3\n";
      is(Sentry::Exception->new(thrown => $message)->value, 'failed');
    };

    it 'keeps lines that only look like calls' => sub {
      my $message = "called at x line 1\n\tno call\nTrace begun at x line 1\n"
        . "main::f called at x line 2\nafter";
      is(Sentry::Exception->new(thrown => $message)->value,
        "called at x line 1\n\tno call\nafter");
    };

    describe 'of hostile messages' => sub {
      my $max = Sentry::Exception->_MAX_MESSAGE_LENGTH;

      it 'cuts them' => sub {
        my $value = Sentry::Exception->new(thrown => 'x' x ($max + 1))->value;
        is $value, 'x' x $max;
      };

      # Took minutes with backtracking regexes; linear work takes milliseconds
      it 'strips stack traces in linear time' => sub {
        my $n = 100_000;
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm 5;
        my @values = map { Sentry::Exception->new(thrown => $_)->value } (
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
      is_deeply [Sentry::Exception->new(thrown => $object)->value],
        ["$object"];
    };

    it 'of an object whose message method dies' => sub {
      my $object = My::Broken->new;
      is_deeply [Sentry::Exception->new(thrown => $object)->value],
        ["$object"];
    };

    it 'of an unblessed reference, scrubbed and limited in depth' => sub {
      my $exception = Sentry::Exception->new(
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
      my $exception = Sentry::Exception->new(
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
      my $exception = Sentry::Exception->new(thrown => [[1 .. 25]]);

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
      my @values = map { Sentry::Exception->new(thrown => $_)->value }
        { nested => \%tied }, \%tied;

      is_deeply [@values, $My::TiedHash::Fetched],
        [qq({\n  "nested" => "HASH(tied)"\n}\n), qq("HASH(tied)"\n), 0];
    };

    it 'of an unblessed reference, dumped once for value and message' => sub {
      my $dumped = 0;
      my $dump   = \&Sentry::Exception::_dump_reference;
      no warnings 'redefine';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      local *Sentry::Exception::_dump_reference = sub ($reference) {
        $dumped++;
        return $dump->($reference);
      };
      my $exception = Sentry::Exception->new(thrown => { code => 42 });

      is_deeply [$exception->value, $exception->message, $dumped],
        [(qq({\n  "code" => 42\n}\n)) x 2, 1];
    };

    it 'of a cyclic unblessed reference' => sub {
      my $cyclic = { name => 'cyclic' };
      $cyclic->{self} = $cyclic;

      like(Sentry::Exception->new(thrown => $cyclic)->value,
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
      my @evals
        = grep { $_->[Sentry::Stacktrace::CALLER_SUBROUTINE] eq '(eval)' }
        $exception->caller_frames->@*;
      is_deeply [map { $_->[Sentry::Stacktrace::CALLER_EVALTEXT] }
          @evals[0, 1]], [q{outer_throw('My::Throwable'); 1}, undef];
    };

    it 'of a Throwable exception' => sub {
      my $exception = thrown(sub { outer_throw('My::Throwable') });
      is_deeply innermost_frames($exception)->[1],
        [$THROW_LINE, 'My::Throwable::throw'];
    };

    it 'of a string recorded by the DieHandler integration' => sub {
      Sentry::Stacktrace::Registry->clear;
      Sentry::Stacktrace::Registry->record("recorded\n",
        [['main', 'x', 1, 'f']]);

      is_deeply(Sentry::Exception->new(thrown => "recorded\n")->caller_frames,
        [['main', 'x', 1, 'f']]);
    };

    it 'is undef if unknown' => sub {
      Sentry::Stacktrace::Registry->clear;
      is_deeply [
        map { Sentry::Exception->new(thrown => $_)->caller_frames }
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
        map { Sentry::Exception->new(thrown => $_)->caller_frames } $framed,
        My::Traced->new(trace => My::Broken::Trace->new)
        ],
        [[['main', 'f.pm', 3, 'f']], undef];
    };

    it 'does not trace an untraced Mojo::Exception' => sub {
      return pass 'needs Mojolicious' unless $Has_mojolicious;
      my $mojo = Mojo::Exception->new('not traced');
      Sentry::Exception->new(thrown => $mojo)->caller_frames;
      is_deeply $mojo->frames, [];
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

      is_deeply summary(Sentry::Exception->new(thrown => $top)->chain),
        [['top', undef], ['middle', 'cause'], ['root', 'previous']];
      is_deeply summary(Sentry::Exception->new(thrown => $middle)->chain),
        [['middle', undef], ['string cause', 'previous']];
    };

    it 'stops at cycles' => sub {
      my $first  = My::Chained->new(message => 'first');
      my $second = My::Chained->new(message => 'second', cause => $first);
      $first->cause($second);

      is_deeply summary(Sentry::Exception->new(thrown => $first)->chain),
        [['first', undef], ['second', 'cause']];
    };

    it 'is limited in length' => sub {
      my $exception = My::Chained->new(message => 0);
      $exception = My::Chained->new(message => $_, cause => $exception)
        for 1 .. 9;

      is_deeply [map { $_->value }
          Sentry::Exception->new(thrown => $exception)->chain],
        [9, 8, 7, 6, 5];
    };

    it 'ignores failing accessors' => sub {
      is_deeply [
        map { $_->thrown } Sentry::Exception->new(thrown => "boom\n")->chain,
        Sentry::Exception->new(thrown => My::Broken->new)->chain
        ],
        ["boom\n", My::Broken->new];
    };
  };
};

runtests;
