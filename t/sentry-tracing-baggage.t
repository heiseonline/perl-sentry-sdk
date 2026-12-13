use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Tracing::Baggage qw(sentry_entries with_sentry_entries);

describe 'Sentry::Internal::Tracing::Baggage' => sub {
  describe 'sentry_entries()' => sub {
    it 'decodes the entries of Sentry' => sub {
      is_deeply
        sentry_entries(
          ' other=1;prop=2 , sentry-release=a%2Cb%20%C3%A4 ;meta,' .
            'sentry-trace_id=abc,malformed,=x,sentry-empty=',
        ),
        { release => "a,b \x{e4}", trace_id => 'abc', empty => '' };
    };

    it 'returns nothing for no header' => sub {
      is_deeply [sentry_entries(undef), sentry_entries('')], [{}, {}];
    };

    # Within the 8192 bytes that are read; linear time: t/linear-work.t
    it 'parses members with long runs of spaces' => sub {
      is_deeply sentry_entries('sentry-a=x' . (' ' x 8100) . 'y'), {
        a => 'x' . (' ' x 8100) . 'y',
      };
    };

    # https://www.w3.org/TR/baggage/#limits
    it 'reads at most 180 members' => sub {
      my $header = join ',', map { "sentry-m$_=$_" } 1 .. 181;
      is_deeply sentry_entries($header), { map { ("m$_" => $_) } 1 .. 180 };
    };

    it 'reads only the members within the first 8192 bytes' => sub {
      my $first = 'sentry-first=' . ('x' x 8157);
      is_deeply
        [
          sentry_entries("$first,sentry-second=12345678"),
          sentry_entries("$first,sentry-second=1234567"),
        ],
        [{ first => 'x' x 8157 }, { first => 'x' x 8157, second => '1234567' }];
    };
  };

  describe 'with_sentry_entries()' => sub {
    it 'keeps the entries of others and replaces those of Sentry' => sub {
      is
        with_sentry_entries('other=1;prop, sentry-release=old,x=2', {
          release => 'new 1,0',
          trace_id => 'abc',
        }),
        'other=1;prop,x=2,sentry-release=new%201%2C0,sentry-trace_id=abc';
    };

    # https://www.w3.org/TR/baggage/#limits: the next service reads the
    # first 180 members within 8192 bytes, so others make room
    it 'drops the last entries of others to stay within 180 members' => sub {
      my $header = with_sentry_entries((join ',', map { "o$_=1" } 1 .. 180), {
        trace_id => 'abc',
        release => 'r',
      });

      is_deeply [split /,/, $header],
        [(map { "o$_=1" } 1 .. 178), 'sentry-release=r', 'sentry-trace_id=abc'];
    };

    it 'drops the last entries of others to stay within 8192 bytes' => sub {
      my $other = 'o=' . ('x' x 8180);
      my $header = with_sentry_entries("a=1,$other,b=2", { trace_id => 'abc' });

      is_deeply [$header, sentry_entries("$header,later=1")],
        ['a=1,sentry-trace_id=abc', { trace_id => 'abc' }];
    };

    it 'keeps all entries of others that fit' => sub {
      my $other = 'o=' . ('x' x (8192 - length(',sentry-trace_id=abc') - 2));
      my $alone = 'o=' . ('x' x 8186) . ',p=1';

      is_deeply
        [
          with_sentry_entries($other, { trace_id => 'abc' }),
          with_sentry_entries($alone, {}),
        ],
        ["$other,sentry-trace_id=abc", $alone];
    };

    it 'encodes UTF-8' => sub {
      is with_sentry_entries(undef, { transaction => "/caf\x{e9}" }),
        'sentry-transaction=%2Fcaf%C3%A9';
    };
  };
};

runtests;
