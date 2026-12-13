use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Result qw(is_result);
use Sentry::Result;

use constant Result => 'Sentry::Result';

package My::Detail {
  use overload '""' => sub { die "stringified\n" }, fallback => 1;
  sub new($class) {
    return bless {}, $class;
  }
}

describe 'Sentry::Result' => sub {
  it 'tells a success by its value' => sub {
    my $result = Result->ok(0);

    is_deeply
      [
        $result->is_ok,
        $result->value,
        $result->reason,
        $result->detail,
        $result->value_or(sub (@) { 'fallback' }),
      ],
      [!!1, 0, undef, undef, 0];
  };

  it 'tells a failure by its reason and detail' => sub {
    my $result = Result->fail('no header', 'X-Trace');
    my @seen;

    is_deeply
      [
        $result->is_ok,
        $result->reason,
        $result->detail,
        $result->value_or(sub (@failure) {
          push @seen, \@failure;
          'fallback';
        }),
        \@seen,
      ],
      [!!0, 'no header', 'X-Trace', 'fallback', [['no header', 'X-Trace']]];
  };

  it 'renders a failure for logs, an error without its newline' => sub {
    is_deeply
      [
        map { $_->message }
          Result->ok('x'),
          Result->fail('no header'),
          Result->fail('setup failed', "oops\n"),
      ],
      [undef, 'no header', 'setup failed: oops'];
  };

  it 'dies with reason and detail when asked for the value of a failure' => sub {
    is_deeply
      [
        map { dies { $_->value } =~ s/ at .*//sr }
          Result->fail('no header'),
          Result->fail('no header', 'X-Trace'),
      ],
      [
        'No value of a failed result: no header',
        'No value of a failed result: no header (X-Trace)',
      ];
  };

  # `parse(...) or die` must not pass a failure, nor `if (parse(...))`
  it 'dies when used as boolean, telling what to call instead' => sub {
    my $failure = Result->fail('no header');

    like dies { my $passed = $failure || 1 },
      qr/\ASentry::Result used as boolean; call is_ok or value_or at \Q${\__FILE__}\E/;
  };

  # As number, a result would be an address: == 1 false, + 0 garbage
  it 'dies when used as number' => sub {
    my $result = Result->ok(1);

    is_deeply
      [
        map { dies { $_->() } =~ s/ at .*//sr }
          sub { $result == 1 },
          sub { $result <=> 1 },
          sub { $result + 0 },
      ],
      [('Sentry::Result used as number; call is_ok or value_or') x 3];
  };

  it 'cannot be changed' => sub {
    my $list = [1];
    my $result = Result->ok($list);
    my @errors = map { dies { $_->() } =~ s/ at .*//sr }
      sub { $result->[1] = 'x' },
      sub { $result->@* = () },
      sub { push $result->@*, 'x' };
    push $list->@*, 2;

    is_deeply [\@errors, $result->value],
      [[('Modification of a read-only value attempted') x 3], [1, 2]];
  };

  it 'takes a non-empty string as reason only' => sub {
    is_deeply
      [
        map { dies { Result->fail($_) } =~ s/ at .*//sr }
          undef,
          '',
          ['no host'],
      ],
      [
        ('A reason of Sentry::Result is a non-empty string, e.g. a constant') x
          3,
      ];
  };

  # A detail may stringify by code of its own, which must not run here
  it 'shows a reference detail of a failure by its address' => sub {
    my $detail = My::Detail->new;

    like dies { Result->fail('no host', $detail)->value },
      qr/\ANo value of a failed result: no host \(My::Detail=HASH\(0x[0-9a-f]+\)\) at /;
  };

  # $result->ok would read like is_ok
  it 'makes results by class methods only' => sub {
    my $result = Result->ok(1);

    is_deeply [map { dies { $result->$_('x') } =~ s/ at .*//sr } qw(ok fail)],
      [
        'Sentry::Result->ok makes a result; ask a result is_ok',
        'Sentry::Result->fail makes a result; ask a result is_ok',
      ];
  };

  it 'shows what it holds as string, references by identity' => sub {
    my $list = [1];

    is_deeply
      [
        map { "$_" }
          Result->ok(0),
          Result->ok(undef),
          Result->ok($list),
          Result->fail('no header'),
          Result->fail('no header', qq{"x"\n}),
      ],
      [
        'ok("0")',
        'ok(undef)',
        "ok($list)",
        'fail("no header")',
        'fail("no header", "\"x\"\n")',
      ];
  };

  it 'compares as strings by what it holds' => sub {
    my $failure = Result->fail('no header', 'x');

    is_deeply
      [
        $failure eq Result->fail('no header', 'x'),
        $failure eq Result->fail('no header', 'y'),
        $failure eq Result->fail('no header'),
      ],
      [!!1, !!0, !!0];
  };

  it 'is compared by is_result of the tests' => sub {
    is_result [Result->ok({ a => [1] }), Result->fail('no header', 'x')],
      [Result->ok({ a => [1] }), Result->fail('no header', 'x')];
  };
};

runtests;
