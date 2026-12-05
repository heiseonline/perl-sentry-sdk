use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Stacktrace::Registry;

my $Registry = 'Sentry::Stacktrace::Registry';

# Frames of `main::run -> My::outer -> My::inner -> die`
my @Die      = ('My',   'My.pm',  3,  '__ANON__');
my @In_inner = ('My',   'My.pm',  8,  'My::inner');
my @Eval     = ('My',   'My.pm',  8,  '(eval)');
my @In_outer = ('main', 'app.pl', 20, 'My::outer');

describe 'Sentry::Stacktrace::Registry' => sub {
  my $original;

  before each => sub {
    $Registry->clear;
    $original = [[@Die], [@In_inner], [@Eval], [@In_outer]];
    $Registry->record("boom\n", $original);
  };

  it 'finds the frames of a message' => sub {
    is_deeply [$Registry->frames_for("boom\n"), $Registry->frames_for('x')],
      [$original, undef];
  };

  it 'keeps the original frames on a rethrow from an outer frame' => sub {
    $Registry->record("boom\n",
      [['My', 'My.pm', 9, '__ANON__'], [@In_outer]]);
    is_deeply $Registry->frames_for("boom\n"), $original;
  };

  it 'keeps the original frames on a rethrow from a Try::Tiny catch block' =>
    sub {
      $Registry->record(
        "boom\n",
        [
          ['My',        'My.pm',       9,  '__ANON__'],
          ['Try::Tiny', 'Try/Tiny.pm', 50, 'My::__ANON__'],
          [@In_outer],
        ]
      );
      is_deeply $Registry->frames_for("boom\n"), $original;
    };

  it 'keeps the original frames on a rethrow from a catch block of the SDK' =>
    sub {
      my @try_catch = ('My', 'My.pm', 8, 'Sentry::Try::try_catch');
      my $thrown    = [
        [@Die],
        ['My',          'My.pm',         5,  'My::inner'],
        ['Sentry::Try', 'Sentry/Try.pm', 20, 'My::__ANON__'],
        ['Sentry::Try', 'Sentry/Try.pm', 17, '(eval)'],
        [@try_catch],
        [@In_outer],
      ];
      $Registry->record("thrown\n", $thrown);
      $Registry->record(
        "thrown\n",
        [
          ['My',          'My.pm',         9,  '__ANON__'],
          ['Sentry::Try', 'Sentry/Try.pm', 26, 'My::__ANON__'],
          [@try_catch], [@In_outer],
        ]
      );
      is_deeply $Registry->frames_for("thrown\n"), $thrown;
    };

  describe 'variables of the frames' => sub {
    my $taken;
    my $elsewhere = [[@Die], ['main', 'app.pl', 30, 'My::other']];
    my $variables = sub ($name) {
      return sub { $taken++; [['My.pm', 3, { '$name' => $name }]] };
    };

    before each => sub {
      $taken = 0;
      $Registry->record("thrown\n", $original, $variables->('first'));
    };

    it 'are taken for a new throw' => sub {
      $Registry->record("thrown\n", $elsewhere, $variables->('new'));
      is_deeply [$Registry->variables_for("thrown\n"), $taken],
        [[['My.pm', 3, { '$name' => 'new' }]], 2];
    };

    it 'are kept on a rethrow, without taking them again' => sub {
      $Registry->record(
        "thrown\n",
        [['My', 'My.pm', 9, '__ANON__'], [@In_outer]],
        $variables->('rethrown')
      );
      is_deeply [$Registry->variables_for("thrown\n"), $taken],
        [[['My.pm', 3, { '$name' => 'first' }]], 1];
    };

    it 'are restored with the throw' => sub {
      my ($frames, $kept)
        = map { $Registry->$_("thrown\n") } qw(frames_for variables_for);
      $Registry->record("thrown\n", $elsewhere, $variables->('new'));
      $Registry->restore_throw("thrown\n", $frames, $kept);

      is_deeply [map { $Registry->$_("thrown\n") }
          qw(frames_for variables_for)],
        [$original, [['My.pm', 3, { '$name' => 'first' }]]];
    };
  };

  # Die handlers in between (e.g. relocating messages) hide that a catch
  # block of the SDK rethrows
  describe 'rethrown by the SDK' => sub {
    my $elsewhere = [[@Die], ['main', 'app.pl', 30, 'My::other']];
    my $rethrow   = sub ($since) {
      eval {
        local $SIG{__DIE__} = sub ($thrown) {
          $Registry->record($thrown, $elsewhere);
        };
        $Registry->rethrow("boom\n", $since);
      };
      return [
        $@,
        $Registry->frames_for("boom\n"),
        $Registry->type_for("boom\n")
      ];
    };

    it 'keep the frames and type of the throw in the code it ran' => sub {
      $Registry->record_type("boom\n", 'My::Type');
      is_deeply $rethrow->($Registry->serial - 1),
        ["boom\n", $original, 'My::Type'];
    };

    # The code ran with the die handler hidden
    it 'are new if not thrown in the code it ran' => sub {
      is_deeply $rethrow->($Registry->serial), ["boom\n", $elsewhere, undef];
    };
  };

  it 'replaces the frames of the same message thrown on another path' => sub {
    my $other = [[@Die], [@In_inner], ['main', 'app.pl', 30, 'My::other']];
    $Registry->record("boom\n", $other);
    is_deeply $Registry->frames_for("boom\n"), $other;
  };

  it 'replaces the frames of the same message thrown elsewhere in the same '
    . 'subroutine' => sub {
      my $other
      = [['My', 'My.pm', 4, '__ANON__'], [@In_inner], [@Eval], [@In_outer]];
      $Registry->record("boom\n", $other);
      is_deeply $Registry->frames_for("boom\n"), $other;
    };

  it 'replaces the frames of a deeper throw of the same message' => sub {
    my $deeper = [
      [@Die],      ['My', 'My.pm', 2, 'My::deeper'],
      [@In_inner], [@Eval],
      [@In_outer]
    ];
    $Registry->record("boom\n", $deeper);
    is_deeply $Registry->frames_for("boom\n"), $deeper;
  };

  # By identity, not by message
  it 'keeps the original frames on a rethrow of a reference' => sub {
    my $exception = bless {}, 'My::Error';
    $Registry->record($exception, $original);
    $Registry->record($exception,
      [['My', 'My.pm', 9, '__ANON__'], [@In_outer]]);

    is_deeply [map { $Registry->frames_for($_) } $exception,
      bless({}, 'My::Error')],
      [$original, undef];
  };

  # E.g. `$template->process(...) or croak $template->error`: Carp's frames
  # are part of the die
  it 'keeps the original frames on a rethrow by croak' => sub {
    my $exception = bless {}, 'My::Error';
    $Registry->record($exception, $original);
    $Registry->record(
      $exception,
      [
        ['Carp', 'Carp.pm', 290, '__ANON__'],
        ['My',   'My.pm',   9,   'Carp::croak'],
        [@In_outer],
      ]
    );

    is_deeply $Registry->frames_for($exception), $original;
  };

  # Try::Tiny calls the try block: a die there is no part of the rethrow
  it 'replaces the frames of a reference thrown again after Try::Tiny' =>
    sub {
      my $exception = bless {}, 'My::Error';
      my $in_try    = [
        [@Die],
        ['Try::Tiny', 'Try/Tiny.pm', 100, 'My::__ANON__'],
        ['Try::Tiny', 'Try/Tiny.pm', 98,  '(eval)'],
        ['My',        'My.pm',       7,   'Try::Tiny::try'],
        [@In_outer],
      ];
      my $thrown_again = [['My', 'My.pm', 8, '__ANON__'], [@In_outer]];
      $Registry->record($exception, $in_try);
      $Registry->record($exception, $thrown_again);

      is_deeply $Registry->frames_for($exception), $in_try;
    };

  # E.g. an exception object kept in a constant
  it 'replaces the frames of the same reference thrown elsewhere' => sub {
    my $exception = bless {}, 'My::Error';
    my $other     = [[@Die], [@In_inner], ['main', 'app.pl', 30, 'My::other']];
    $Registry->record($exception, $original);
    $Registry->record($exception, $other);

    is_deeply $Registry->frames_for($exception), $other;
  };

  describe 'reported exceptions' => sub {
    my $exception;

    before each => sub {
      $exception = bless {}, 'My::Error';
      $Registry->record($exception, $original);
      $Registry->mark_reported($_) for "boom\n", $exception;
    };

    it 'stay reported when rethrown' => sub {
      my $rethrow = [['My', 'My.pm', 9, '__ANON__'], [@In_outer]];
      $Registry->record($_, $rethrow) for "boom\n", $exception;

      is_deeply [
        map { $Registry->is_reported($_) } "boom\n", $exception,
        bless({}, 'My::Error'),                      "other\n"
        ],
        [!!1, !!1, !!0, !!0];
    };

    it 'stay reported when captured before they are thrown' => sub {
      $Registry->clear;
      my $unthrown = bless {}, 'My::Error';
      $Registry->mark_reported($_)     for "unthrown\n", $unthrown;
      $Registry->record($_, $original) for "unthrown\n", $unthrown;

      is_deeply [
        map { [$Registry->is_reported($_), $Registry->frames_for($_)] }
          "unthrown\n",
        $unthrown
        ],
        [[!!1, $original], [!!1, $original]];
    };

    it 'are new ones when thrown again elsewhere' => sub {
      my $other = [[@Die], [@In_inner], ['main', 'app.pl', 30, 'My::other']];
      $Registry->record($_, $other) for "boom\n", $exception;

      is_deeply [map { $Registry->is_reported($_) } "boom\n", $exception],
        [!!0, !!0];
    };
  };

  it 'knows recent exceptions, thrown or captured' => sub {
    my ($thrown, $captured, $other) = map { bless {}, 'My::Error' } 1 .. 3;
    $Registry->record($thrown, [[@Die]]);
    $Registry->mark_reported($captured);

    is_deeply [map { $Registry->knows($_) } "boom\n",
      'x', $thrown, $captured, $other],
      [!!1, !!0, !!1, !!1, !!0];
  };

  it 'finds the latest message naming its place a text ends with' => sub {
    my $older = "boom at My.pm line 3.\n";
    my $boom  = "failed: boom at My.pm line 3.\n";
    $Registry->record($_, [[@Die]]) for $older, $boom;

    is_deeply [
      map { $Registry->message_ending($_) } "Request failed: $boom",
      "failed:$older", $older, "boom\n", "x boom\n", "x$older"
      ],
      [$boom, undef, $older, "boom\n", undef, undef];
  };

  it 'forgets the oldest messages' => sub {
    $Registry->record("message $_\n", [[@Die]]) for 1 .. 20;
    is_deeply [
      map { defined $Registry->frames_for($_) } "boom\n",
      "message 1\n", "message 20\n"
      ],
      [!!0, !!1, !!1];
  };
};

runtests;
