use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(capture);
use Test::More;

# The spec runner of the other tests (Local::Spec), tested without itself:
# each spec runs in a perl of its own, whose TAP is compared

# Runs the spec, in the environment given (without CI and SPEC_FILTER
# else); returns its exit status, the top level of its TAP with what the
# spec printed (no subtest details, no comments), and STDERR
sub run_spec($spec, %env) {
  local $ENV{CI} = $env{CI};
  local $ENV{SPEC_FILTER} = $env{SPEC_FILTER};
  delete local $ENV{CI} if !defined $env{CI};
  delete local $ENV{SPEC_FILTER} if !defined $env{SPEC_FILTER};
  my ($stdout, $stderr, $status) = capture {
    system $^X,
      "-I$FindBin::RealBin/../lib",
      "-I$FindBin::RealBin/lib",
      '-e',
      "\$| = 1; use Local::Spec; $spec";
    $? >> 8;
  };
  return ($status, [grep { !/\A\s|\A#/ } split /\n/, $stdout], $stderr);
}

subtest 'runs examples in subtests, each within the hooks of its groups' => sub {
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
      ],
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
      'broken',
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

  is_deeply
    [
      $status,
      $output,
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
      'around did not run the example',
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

  is_deeply [$status, $output, [$stderr =~ /^# (no server|cleanup failed)$/mg]],
    [
      2,
      [
        'not ok 1 - broken (before all)',
        'ok 2 - fine example',
        'not ok 3 - fine (after all)',
        '1..3',
      ],
      ['no server', 'cleanup failed'],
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
    [0, ['ok 1 - todo', 'ok 2 - skips', 'ok 3 # skip not here', '1..3']];
};

subtest 'runs on_finish code after the example and its hooks, last first' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    describe 'group' => sub {
      before all => sub { on_finish { print "after the group\n" } };
      before each => sub { on_finish { print "registered before\n" } };
      after each  => sub { print "after each\n" };
      after all   => sub { print "after all\n" };
      it 'registers' => sub {
        on_finish { print "first\n" };
        on_finish { die "broken\n" };
        on_finish { print "last\n" };
        pass;
      };
      it 'goes on' => sub { pass };
    };
    runtests;
    SPEC

  is_deeply [$status, $output, [$stderr =~ /^\s*# (broken)$/mg]],
    [
      1,
      [
        'after each',
        'last',
        'first',
        'registered before',
        'not ok 1 - group registers',
        'after each',
        'registered before',
        'ok 2 - group goes on',
        'after all',
        'after the group',
        '1..2',
      ],
      ['broken'],
    ];
};

subtest 'rejects on_finish outside examples and hooks' => sub {
  my ($status, undef, $stderr) = run_spec(q{on_finish { }});

  is_deeply [$status, $stderr =~ /^(.+?) at /],
    [255, 'on_finish belongs in an example or a hook'];
};

subtest 'skips examples and groups, without their hooks' => sub {
  my ($status, $output) = run_spec(<<~'SPEC');
    before each => sub { print "before each\n" };
    it 'skipped' => { skip => 'not here' } => sub { fail };
    it 'skipped without reason' => { skip => 1 } => sub { fail };
    describe 'group' => { skip => 'nor here' } => sub {
      before all => sub { print "never\n" };
      it 'example' => sub { fail };
      describe 'inner' => sub { it 'example' => sub { fail } };
    };
    it 'runs' => sub { pass };
    runtests;
    SPEC

  is_deeply [$status, $output],
    [
      0,
      [
        'ok 1 # skip skipped: not here',
        'ok 2 # skip skipped without reason: skipped',
        'ok 3 # skip group example: nor here',
        'ok 4 # skip group inner example: nor here',
        'before each',
        'ok 5 - runs',
        '1..5',
      ],
    ];
};

subtest 'runs todo examples without failing, reminds of those to write' => sub {
  my ($status, $output) = run_spec(<<~'SPEC');
      it 'fails' => { todo => 'not yet' } => sub { fail };
      describe 'group' => { todo => 1 } => sub {
        it 'passes' => sub { pass };
      };
      it 'to write' => { todo => 'some day' };
      runtests;
      SPEC

  is_deeply [$status, $output],
    [
      0,
      [
        'not ok 1 - fails # TODO not yet',
        'ok 2 - group passes # TODO todo',
        'not ok 3 # TODO & SKIP to write: some day',
        '1..3',
      ],
    ];
};

subtest 'fails the hooks of a todo group as todo' => sub {
  my ($status, $output) = run_spec(<<~'SPEC');
    describe 'group' => { todo => 'broken setup' } => sub {
      before all => sub { die "no server\n" };
      it 'example' => sub { pass };
    };
    runtests;
    SPEC

  is_deeply [$status, $output],
    [0, ['not ok 1 - group (before all) # TODO broken setup', '1..1']];
};

subtest 'runs only the examples marked only, but fails in CI' => sub {
  my $spec = <<~'SPEC';
    it 'left out' => sub { pass };
    describe 'other' => sub {
      before all => sub { print "in CI only\n" };
      it 'left out' => sub { pass };
    };
    it 'marked' => { only => 1 } => sub { pass };
    describe 'group' => { only => 1 } => sub {
      it 'example' => sub { pass };
    };
    runtests;
    SPEC
  my ($status, $output) = run_spec($spec);
  my ($ci_status, $ci_output, $ci_stderr) = run_spec($spec, CI => 'true');

  is_deeply
    [
      $status,
      $output,
      $ci_status,
      $ci_output,
      [$ci_stderr =~ /^# (marked|group)$/mg],
    ],
    [
      0,
      [
        'ok 1 # skip left out: not marked only',
        'ok 2 # skip other left out: not marked only',
        'ok 3 - marked',
        'ok 4 - group example',
        '1..4',
      ],
      1,
      [
        'not ok 1 - only is for development, not for CI',
        'ok 2 - left out',
        'in CI only',
        'ok 3 - other left out',
        'ok 4 - marked',
        'ok 5 - group example',
        '1..5',
      ],
      ['marked', 'group'],
    ];
};

subtest 'runs the examples SPEC_FILTER matches, or none' => sub {
  my $spec = <<~'SPEC';
    describe 'group' => sub {
      before all => sub { print "before all\n" };
      it 'first' => sub { pass };
      it 'second' => sub { pass };
    };
    describe 'other' => sub {
      before all => sub { print "never\n" };
      it 'third' => sub { pass };
    };
    runtests;
    SPEC

  is_deeply
    [
      [run_spec($spec, SPEC_FILTER => 'group sec')],
      [run_spec($spec, SPEC_FILTER => 'fourth')],
    ],
    [
      [0, ['before all', 'ok 1 - group second', '1..1'], ''],
      [0, ["1..0 # SKIP SPEC_FILTER 'fourth' matches nothing"], ''],
    ];
};

subtest 'fails an example whose error an around hook caught' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    around sub ($example) { eval { $example->() } };
    it 'dies' => sub { pass; die "broken\n" };
    runtests;
    SPEC

  is_deeply [$status, $output, [$stderr =~ /^\s*# (broken)$/mg]],
    [1, ['not ok 1 - dies', '1..1'], ['broken']];
};

subtest 'tells where a failing example is defined' => sub {
  my ($status, undef, $stderr) = run_spec(<<~'SPEC');
    it 'fails' => sub { fail };
    it_each 'fails %s' => [1] => sub ($) { fail };
    it 'passes' => sub { pass };
    runtests;
    SPEC

  is_deeply
    [
      $status,
      [$stderr =~ /^\s*# (The example is defined at -e line \d+\.)$/mg],
    ],
    [
      2,
      [
        'The example is defined at -e line 1.',
        'The example is defined at -e line 2.',
      ],
    ];
};

subtest 'rejects a SPEC_FILTER that is no regex' => sub {
  my ($status, undef, $stderr) = run_spec(
    q{it 'x' => sub { pass }; runtests;},
    SPEC_FILTER => '(',
  );

  is_deeply [$status, $stderr =~ /^(SPEC_FILTER is no regex): /m],
    [255, 'SPEC_FILTER is no regex'];
};

subtest 'rejects unknown options' => sub {
  my ($status, undef, $stderr) = run_spec(
    q{it 'x' => { focus => 1 } => sub { }},
  );

  is_deeply [$status, $stderr =~ /^(.+?) at /],
    [255, q{it 'x': unknown options focus}];
};

subtest 'runs an example per row of a table' => sub {
  my ($status, $output) = run_spec(<<~'SPEC');
    it_each '%s plus %s' => [[1, 1, 2], [2, 3, 5]] => sub ($a, $b, $sum) {
      print "$a + $b = $sum\n";
      is $a + $b, $sum;
    };
    it_each '{name} is {value}' => [{ name => 'one', value => 1 }]
      => sub ($row) { print "$row->{name}\n"; pass };
    runtests;
    SPEC

  is_deeply [$status, $output],
    [
      0,
      [
        '1 + 1 = 2',
        'ok 1 - 1 plus 1',
        '2 + 3 = 5',
        'ok 2 - 2 plus 3',
        'one',
        'ok 3 - one is 1',
        '1..3',
      ],
    ];
};

subtest 'tells whether code dies' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    it 'dies' => sub {
      is_deeply [dies { die "broken\n" }, dies { 1 }], ["broken\n", undef];
    };
    it 'lives' => sub {
      is_deeply [lives { 1 }, lives { die "broken\n" }], [!!1, !!0];
    };
    runtests;
    SPEC

  is_deeply [$status, $output, [$stderr =~ /^\s*# (died: broken)$/mg]],
    [0, ['ok 1 - dies', 'ok 2 - lives', '1..2'], ['died: broken']];
};

subtest 'fails examples that warn, unless the warnings are caught' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    warn "at load\n";
    it 'warns' => sub { pass; warn "unexpected\n" };
    it 'catches' => sub {
      is_deeply warnings_of { warn "expected\n" }, ["expected\n"];
    };
    it 'forks' => sub {
      my $pid = fork // die;
      if (!$pid) { warn "in the child\n"; POSIX::_exit(0) }
      waitpid $pid, 0;
      pass;
    };
    runtests;
    warn "after the run\n";
    SPEC

  is_deeply
    [
      $status,
      $output,
      [
        $stderr =~
          /^\s*(?:# )?(at load|unexpected|in the child|after the run)$/mg,
      ],
    ],
    [
      2,
      [
        'not ok 1 - no warning outside examples',
        'not ok 2 - warns',
        'ok 3 - catches',
        'ok 4 - forks',
        '1..4',
      ],
      ['at load', 'unexpected', 'in the child', 'after the run'],
    ];
};

subtest 'runtests returns true for do FILE, outside groups only' => sub {
  my ($status, $output, $stderr) = run_spec(<<~'SPEC');
    it 'example' => sub { pass };
    print runtests() ? "true\n" : "false\n";
    describe 'group' => sub { runtests };
    SPEC

  is_deeply
    [
      $status,
      $output,
      $stderr =~
        /^(runtests belongs at the end of the file, outside describe) at /m,
    ],
    [
      255,
      ['ok 1 - example', '1..1', 'true'],
      'runtests belongs at the end of the file, outside describe',
    ];
};

subtest 'rejects definitions without code' => sub {
  is_deeply
    [
      map {
        my ($status, undef, $stderr) = run_spec($_);
        [$status, $stderr =~ /^(.+?) at /];
      } q{it 'pending'}, q{describe 'group' => 1}, q{before every => sub { }},
    ],
    [
      [255, '"pending" needs a code reference'],
      [255, 'describe needs a name and a code reference'],
      [255, q{before needs 'each' or 'all' and a code reference}],
    ];
};

done_testing;
