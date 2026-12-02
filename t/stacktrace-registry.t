# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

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

  it 'forgets the oldest messages' => sub {
    $Registry->record("message $_\n", [[@Die]]) for 1 .. 20;
    is_deeply [
      map { defined $Registry->frames_for($_) ? 1 : 0 } "boom\n",
      "message 1\n", "message 20\n"
      ],
      [0, 1, 1];
  };
};

runtests;
