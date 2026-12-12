use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use B            ();
use Scalar::Util qw(dualvar);
use Test::More;
use Sentry::Internal::JSON qw(decode_json encode_json false true);

# Cpanel::JSON::XS is optional: the bytes must not depend on it. The child
# encodes without it.
my $Payload = <<'PERL';
{
  package My::Id;
  sub TO_JSON { 'abc' }
}
{
  package My::Named;
  use overload '""' => sub {'named'}, fallback => 1;
}
{
  package My::Failing;
  use overload '""' => sub {'failing'}, fallback => 1;
  sub TO_JSON { die "no JSON\n" }
}
my $number = '42';
my $used_as_number = $number + 0;
my $numeric_string = '12';
my $infinity = 9**9**9;
my $cycle = [];
push @$cycle, $cycle;
my $payload = {
  booleans  => [Sentry::Internal::JSON::true(), Sentry::Internal::JSON::false(), \1, \0, \'yes', \''],
  numbers   => [1, -2, 0.5, 1700000000.123456, 1700000000.1234567, 0.1 + 0.2, $used_as_number],
  infinite  => [$infinity, -$infinity],
  strings   => ['42', '1700000000.123456', "caf\x{e9}", "\x{1F600}", "a\n\"b\"/", $numeric_string],
  invalid   => { "\x{D800}" => ["a\x{DFFF}b", "\x{110000}", "\x{7FFFFFFF}"] },
  object    => bless({}, 'My::Id'),
  objects   => [bless({}, 'My::Named'), bless([], 'My::Failing'), version->declare('1.2.3')],
  cycle     => $cycle,
  undefined => undef,
  nested    => { b => [{}], a => {} },
};
PERL

sub encode_in_child ($hide) {
  my $code = <<"PERL";
unshift \@INC, sub { die "hidden\\n" if \$_[1] eq 'Cpanel/JSON/XS.pm' } if $hide;
require Sentry::Internal::JSON;
$Payload
binmode STDOUT;
print Sentry::Internal::JSON::encode_json(\$payload);
PERL
  open my $child, '-|', $^X, (map {"-I$_"} @INC), '-e', $code
    or die "Cannot run perl: $!";
  local $/;
  return scalar <$child>;
}

subtest 'encoding does not depend on Cpanel::JSON::XS' => sub {
  my $expected
    = '{"booleans":[true,false,true,false,true,false],"cycle":[null],'
    . '"infinite":["Inf","-Inf"],'
    . qq{"invalid":{"\xef\xbf\xbd":["a\xef\xbf\xbdb","\xef\xbf\xbd","\xef\xbf\xbd"]},}
    . '"nested":{"a":{},"b":[{}]},'
    . '"numbers":[1,-2,0.5,1700000000.123456,1700000000.1234567,0.30000000000000004,42],"object":"abc",'
    . '"objects":["named","failing","1.2.3"],'
    . qq{"strings":["42","1700000000.123456","caf\xc3\xa9","\xf0\x9f\x98\x80","a\\n\\"b\\"/","12"],}
    . '"undefined":null}';

  is encode_in_child(1), $expected, 'JSON::PP';
  is encode_in_child(0), $expected, 'with Cpanel::JSON::XS if installed';
};

subtest 'numbers keep all their digits' => sub {
  {

    package My::Timestamp;
    sub TO_JSON {1700000000.123456}
  }
  require Tie::Array;
  tie my @tied, 'Tie::StdArray';
  @tied = (1700000000.123456);
  my $data = {
    start  => 1700000000.123456,
    text   => '1700000000.123456',
    list   => [1700000000.123456],
    object => bless({}, 'My::Timestamp'),
    tied   => \@tied,
  };
  my @flags = map { B::svref_2object(\$_)->FLAGS } $data->{start},
    $data->{list}[0];

  is encode_json(1700000000.123456), '1700000000.123456', 'alone';
  is encode_json($data),
      '{"list":[1700000000.123456],"object":1700000000.123456,'
    . '"start":1700000000.123456,"text":"1700000000.123456",'
    . '"tied":[1700000000.123456]}', 'in containers, of objects, as text';
  is_deeply [
    (map { B::svref_2object(\$_)->FLAGS } $data->{start}, $data->{list}[0]),
    $data->{start}, $data->{list},
    ],
    [@flags, 1700000000.123456, [1700000000.123456]],
    'the data encoded stays as it was';
};

subtest 'other references become strings' => sub {
  like encode_json([sub { }, \*STDOUT, \\1]),
    qr/\A\["CODE\(0x\w+\)","GLOB\(0x\w+\)","REF\(0x\w+\)"\]\z/;
};

subtest 'objects whose stringification dies' => sub {
  {

    package My::Unprintable;
    use overload '""' => sub { die "no string\n" }, fallback => 1;
  }
  like encode_json([bless {}, 'My::Unprintable']),
    qr/\A\["My::Unprintable=HASH\(0x\w+\)"\]\z/;
};

subtest 'data nested too deep becomes null' => sub {
  my $deep = my $inner = [];
  $inner = $inner->[0] = [] for 1 .. 600;

  my $json = encode_json($deep);
  is_deeply [scalar(() = $json =~ /\[/g), !!($json =~ /null/)], [500, !!1];
};

subtest 'NaN becomes a string' => sub {
  my $nan = 9**9**9 - 9**9**9;
  is encode_json([$nan]), qq{["$nan"]};
};

subtest 'dualvars are what the codec makes of them' => sub {
  is encode_json([dualvar(5, 'five'), dualvar(1.5, '1.5')]), '["five",1.5]';
};

# Data that needs nothing is handed to the codec as it is: the codec must
# see the same scalars, and the caller's data must stay as it was
subtest 'the data encoded stays as it was' => sub {
  my $numeric_string = '12';
  my $bytes          = "Gr\xc3\xb6\xc3\x9fe";
  my $object         = bless {}, 'My::Untouched';
  my $data           = {
    plain  => { list => [$numeric_string, 1, undef], name => 'x' },
    bytes  => [$bytes],
    object => $object,
    shared => [],
  };
  $data->{again} = $data->{shared};
  my $before = B::svref_2object(\$data->{plain}{list}[0])->FLAGS;

  is encode_json($data),
      qq({"again":[],"bytes":["Gr\xc3\xb6\xc3\x9fe"],"object":")
    . "$object"
    . '","plain":{"list":["12",1,null],"name":"x"},"shared":[]}';
  is_deeply [
    B::svref_2object(\$data->{plain}{list}[0])->FLAGS,
    utf8::is_utf8($data->{bytes}[0]),
    $data->{bytes}[0],
    $data->{object},
    ],
    [$before, !!0, $bytes, $object];
};

subtest 'tied containers are read once, by the SDK' => sub {
  require Tie::Hash;
  {

    package My::CountingHash;
    use parent -norequire, 'Tie::StdHash';
    our $Reads = 0;
    sub FETCH ($self, $key) { $Reads++; return $self->{$key} }
  }
  tie my %tied, 'My::CountingHash';
  %tied = (a => 1);

  is_deeply [encode_json({ tied => \%tied }), $My::CountingHash::Reads],
    ['{"tied":{"a":1}}', 1];
};

subtest 'decoding' => sub {
  is_deeply decode_json('{"a":[true,false,null,1,"é"]}'),
    { a => [true, false, undef, 1, "\x{e9}"] };
  is ref decode_json('true'), ref true, 'booleans of either decoder';
};

subtest 'booleans' => sub {
  is_deeply [map { !!$_ } true, false], [!!1, !!0];
  is encode_json([true, false]), '[true,false]';
};

# Byte strings from CGI parameters, DBI or die messages of code without
# "use utf8" are UTF-8 more often than Latin-1
subtest 'UTF-8 bytes are decoded, other bytes are Latin-1' => sub {
  my $bytes = "Gr\xc3\xb6\xc3\x9fe";
  my $data  = {
    $bytes    => [$bytes, "caf\xe9", "Gr\x{f6}\x{df}e", 'plain', 42],
    "caf\xe9" => "\xe2\x82\xac \xff",
  };

  is_deeply decode_json(encode_json($data)),
    {
      "Gr\x{f6}\x{df}e" =>
      ["Gr\x{f6}\x{df}e", "caf\x{e9}", "Gr\x{f6}\x{df}e", 'plain', 42],
      "caf\x{e9}" => "\x{e2}\x{82}\x{ac} \x{ff}",
    };
};

done_testing;
