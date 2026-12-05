use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Local::Capture qw(capture);
use Test::More;

# The spec runner of the other tests (Local::Spec), tested without itself:
# each spec runs in a perl of its own, whose TAP is compared

# Runs the spec; returns its exit status, the top level of its TAP with
# what the spec printed (no subtest details, no comments), and STDERR
sub run_spec ($spec) {
  my ($stdout, $stderr, $status) = capture {
    system $^X, "-I$FindBin::RealBin/../lib", "-I$FindBin::RealBin/lib", '-e',
      "\$| = 1; use Local::Spec; $spec";
    $? >> 8;
  };
  return ($status, [grep { !/\A\s|\A#/ } split /\n/, $stdout], $stderr);
}

subtest 'runs examples in subtests, each within the hooks of its groups' =>
  sub {
    my ($status, $output) = run_spec(<<~'SPEC');
      before all => sub { print "before all\n" };
      after all  => sub { print "after all\n" };
      describe 'outer' => sub {
        before all  => sub { print "outer before all\n" };
        before each => sub { print "outer before each\n" };
        before sub { print "outer before each, implicitly\n" };
        after each  => sub { print "outer after each\n" };
        after all   => sub { print "outer after all\n" };
        around sub ($example) {
          print "outer around\n";
          $example->();
          print "outer around end\n";
        };
        it 'first' => sub { print "first\n"; pass };
        context 'inner' => sub {
          before each => sub { print "inner before each\n" };
          after each  => sub { print "inner after each\n" };
          they 'second' => sub { print "second\n"; pass };
        };
        describe 'without examples' => sub {
          before all => sub { print "never\n" };
        };
        it "  third\n  example " => sub { print "third\n"; pass };
      };
      runtests;
      SPEC

    is_deeply [$status, $output],
    [
      0,
      [
        'before all',
        'outer before all',
        'outer around',
        'outer before each',
        'outer before each, implicitly',
        'first',
        'outer after each',
        'outer around end',
        'ok 1 - outer first',
        'outer around',
        'outer before each',
        'outer before each, implicitly',
        'inner before each',
        'second',
        'inner after each',
        'outer after each',
        'outer around end',
        'ok 2 - outer inner second',
        'outer around',
        'outer before each',
        'outer before each, implicitly',
        'third',
        'outer after each',
        'outer around end',
        'ok 3 - outer third example',
        'outer after all',
        'after all',
        '1..3',
      ]
    ];
  };

subtest 'fails an example that dies, after its after each hooks' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    describe 'group' => sub {
      before each => sub { print "before each\n" };
      after each  => sub { print "after each\n" };
      it 'dies' => sub { pass; die "broken\n" };
      it 'goes on' => sub { pass };
    };
    runtests;
    SPEC

  is_deeply [$status, $output, $stderr =~ /^\s*# (broken)$/m],
    [
      1,
      [
        'before each',
        'after each',
        'not ok 1 - group dies',
        'before each',
        'after each',
        'ok 2 - group goes on',
        '1..2',
      ],
      'broken'
    ];
};

subtest 'fails an example whose hooks die, after the other after hooks' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    describe 'before' => sub {
      before each => sub { die "before broken\n" };
      after each  => sub { print "not after a broken before\n" };
      it 'example' => sub { print "not run\n" };
    };
    describe 'after' => sub {
      after each => sub { die "after broken\n" };
      after each => sub { print "after a broken after\n" };
      it 'example' => sub { pass };
    };
    describe 'around' => sub {
      around sub ($example) { };
      it 'example' => sub { print "not run\n" };
    };
    runtests;
    SPEC

  is_deeply [
    $status, $output,
    [$stderr =~ /^\s*# (\w+ broken)$/mg],
    $stderr =~ /^\s*# (around did not run the example) at /m,
    ],
    [
      3,
      [
        'not ok 1 - before example',
        'after a broken after',
        'not ok 2 - after example',
        'not ok 3 - around example',
        '1..3',
      ],
      ['before broken', 'after broken'],
      'around did not run the example'
    ];
};

subtest 'skips the examples of a group whose before all hook dies' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    describe 'broken' => sub {
      before all => sub { die "no server\n" };
      after all  => sub { print "not after a broken before all\n" };
      it 'example' => sub { print "not run\n" };
    };
    describe 'fine' => sub {
      it 'example' => sub { pass };
      after all => sub { die "cleanup failed\n" };
    };
    runtests;
    SPEC

  is_deeply [$status, $output,
    [$stderr =~ /^# (no server|cleanup failed)$/mg]],
    [
      2,
      [
        'not ok 1 - broken (before all)',
        'ok 2 - fine example',
        'not ok 3 - fine (after all)',
        '1..3',
      ],
      ['no server', 'cleanup failed']
    ];
};

subtest 'supports TODO and skip within examples' => sub {
  my ($status, $output) = run_spec(<<~'SPEC');
    it 'todo' => sub { local our $TODO = 'later'; fail };
    it 'skips' => sub {
      SKIP: { skip 'not here', 1; fail }
    };
    it 'skips all' => sub { plan skip_all => 'not here'; fail };
    runtests;
    SPEC

  is_deeply [$status, $output],
    [0, ['ok 1 - todo', 'ok 2 - skips', 'ok 3 # skip not here', '1..3',]];
};

subtest 'runtests returns true for do FILE, outside groups only' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    it 'example' => sub { pass };
    print runtests() ? "true\n" : "false\n";
    describe 'group' => sub { runtests };
    SPEC

  is_deeply [
    $status,
    $output,
    $stderr
      =~ /^(runtests belongs at the end of the file, outside describe) at /m
    ],
    [
      255,
      ['ok 1 - example', '1..1', 'true'],
      'runtests belongs at the end of the file, outside describe'
    ];
};

subtest 'rejects definitions without code' => sub {
  is_deeply [
    map {
      my ($status, undef, $stderr) = run_spec($_);
      [$status, $stderr =~ /^(.+?) at /]
    } q{it 'pending'},
    q{describe 'group' => 1},
    q{before every => sub { }},
    ],
    [
      [255, '"pending" needs a code reference'],
      [255, 'describe needs a name and a code reference'],
      [255, q{before needs 'each' or 'all' and a code reference}],
    ];
};

done_testing;
