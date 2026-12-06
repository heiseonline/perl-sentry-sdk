use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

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
  numbers   => [1, -2, 0.5, 1700000000.123456, $used_as_number],
  infinite  => [$infinity, -$infinity],
  strings   => ['42', "caf\x{e9}", "\x{1F600}", "a\n\"b\"/", $numeric_string],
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
    . '"numbers":[1,-2,0.5,1700000000.12346,42],"object":"abc",'
    . '"objects":["named","failing","1.2.3"],'
    . qq{"strings":["42","caf\xc3\xa9","\xf0\x9f\x98\x80","a\\n\\"b\\"/","12"],}
    . '"undefined":null}';

  is encode_in_child(1), $expected, 'JSON::PP';
  is encode_in_child(0), $expected, 'with Cpanel::JSON::XS if installed';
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
