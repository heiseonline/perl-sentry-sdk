use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Result qw(is_result);
use Sentry::Result;
use Test2::API qw(intercept);

use constant Result => 'Sentry::Result';

# The comparison of Sentry::Result (Local::Result)

# Whether is_result passed, and what it reported if not (addresses left
# out)
sub outcome($got, $expected) {
  my $events = intercept { is_result($got, $expected) };
  my ($ok) = grep { $_->isa('Test2::Event::Ok') } @$events;
  my @diag = grep { !/\A\s*Failed test/ }
    map { $_->message =~ s/\n\z//r =~ s/\(0x[0-9a-f]+\)//gr }
    grep { $_->isa('Test2::Event::Diag') }
    @$events;
  return [!!$ok->pass, @diag];
}

sub differing($path, $got, $expected, @results) {
  return [
    !!0,
    "    Structures begin differing at:\n" .
      "         \$got$path = $got\n" .
      "    \$expected$path = $expected",
    @results ? "got:      $results[0]\nexpected: $results[1]" : (),
  ];
}

describe 'is_result' => sub {
  it 'passes for results holding the same, also in lists' => sub {
    is_deeply
      outcome(
        [Result->ok({ a => [1] }), Result->fail('no host', 'x'), 'y'],
        [Result->ok({ a => [1] }), Result->fail('no host', 'x'), 'y'],
      ),
      [!!1];
  };

  it 'unwraps results everywhere: in lists, hashes and results' => sub {
    is_deeply
      [
        outcome(
          { a => [Result->ok(Result->fail('no host'))] },
          { a => [Result->ok(Result->fail('no host'))] },
        ),
        outcome(
          { a => [Result->ok(Result->fail('no host'))] },
          { a => [Result->ok(Result->fail('no port'))] },
        ),
      ],
      [
        [!!1],
        differing(
          '->{a}[0][2][2]',
          q{'no host'},
          q{'no port'},
          '{a => [ok(fail("no host"))]}',
          '{a => [ok(fail("no port"))]}',
        ),
      ];
  };

  # A plain list must not pass for a result
  it 'tells results from plain values that look like them' => sub {
    is_deeply
      [
        outcome(Result->ok(1), ['ok', 1])->[0],
        outcome([Result->fail('no host')], [['fail', 'no host', undef]])->[0],
        outcome(Result->ok(1), 1)->@[0, 2],
      ],
      [!!0, !!0, !!0, qq{got:      ok("1")\nexpected: "1"}];
  };

  it 'shows both sides of what differs, results as a whole' => sub {
    is_deeply
      [
        outcome([Result->fail('no host')], [Result->fail('no project id')]),
        outcome(Result->fail('no host', 'a'), Result->fail('no host')),
        outcome(Result->ok({ a => [1] }), Result->ok({ a => [2] })),
        outcome(Result->ok(1), Result->fail('no host')),
      ],
      [
        differing(
          '->[0][2]',
          q{'no host'},
          q{'no project id'},
          '[fail("no host")]',
          '[fail("no project id")]',
        ),
        differing(
          '->[3]',
          q{'a'},
          'undef',
          'fail("no host", "a")',
          'fail("no host")',
        ),
        differing(
          '->[2]{a}[0]',
          q{'1'},
          q{'2'},
          'ok({a => ["1"]})',
          'ok({a => ["2"]})',
        ),
        differing('->[1]', q{'ok'}, q{'fail'}, 'ok("1")', 'fail("no host")'),
      ];
  };
};

runtests;
