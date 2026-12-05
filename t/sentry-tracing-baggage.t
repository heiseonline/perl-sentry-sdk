use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::LinearTime        qw(linear_ok);
use Sentry::Tracing::Baggage qw(sentry_entries with_sentry_entries);

describe 'Sentry::Tracing::Baggage' => sub {
  describe 'sentry_entries()' => sub {
    it 'decodes the entries of Sentry' => sub {
      is_deeply sentry_entries(
            ' other=1;prop=2 , sentry-release=a%2Cb%20%C3%A4 ;meta,'
          . 'sentry-trace_id=abc,malformed,=x,sentry-empty='),
        { release => "a,b \x{e4}", trace_id => 'abc', empty => '' };
    };

    it 'returns nothing for no header' => sub {
      is_deeply [sentry_entries(undef), sentry_entries('')], [{}, {}];
    };

    # Within the 8192 bytes that are read
    it 'parses members in linear time' => sub {
      linear_ok(
        sub ($size) {
          my $member = 'sentry-a=x' . (' ' x $size) . 'y';
          sub { sentry_entries($member) }
        },
        2000
      );
      is_deeply sentry_entries('sentry-a=x' . (' ' x 8100) . 'y'),
        { a => 'x' . (' ' x 8100) . 'y' };
    };

    # https://www.w3.org/TR/baggage/#limits
    it 'reads at most 180 members' => sub {
      my $header = join ',', map {"sentry-m$_=$_"} 1 .. 181;
      is_deeply sentry_entries($header), { map { ("m$_" => $_) } 1 .. 180 };
    };

    it 'reads only the members within the first 8192 bytes' => sub {
      my $first = 'sentry-first=' . ('x' x 8157);
      is_deeply [
        sentry_entries("$first,sentry-second=12345678"),
        sentry_entries("$first,sentry-second=1234567"),
        ],
        [{ first => 'x' x 8157 }, { first => 'x' x 8157, second => '1234567' }];
    };
  };

  describe 'with_sentry_entries()' => sub {
    it 'keeps the entries of others and replaces those of Sentry' => sub {
      is with_sentry_entries(
        'other=1;prop, sentry-release=old,x=2',
        { release => 'new 1,0', trace_id => 'abc' }
        ),
        'other=1;prop,x=2,sentry-release=new%201%2C0,sentry-trace_id=abc';
    };

    it 'encodes UTF-8' => sub {
      is with_sentry_entries(undef, { transaction => "/caf\x{e9}" }),
        'sentry-transaction=%2Fcaf%C3%A9';
    };
  };
};

runtests;
