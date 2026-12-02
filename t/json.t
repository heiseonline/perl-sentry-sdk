use Sentry::Base;

use Test::More;
use Sentry::JSON qw(decode_json encode_json false true);

# Cpanel::JSON::XS is optional: the bytes must not depend on it. The child
# encodes without it.
my $Payload = <<'PERL';
{
  package My::Id;
  sub TO_JSON { 'abc' }
}
my $number = '42';
my $used_as_number = $number + 0;
my $payload = {
  booleans  => [Sentry::JSON::true(), Sentry::JSON::false(), \1, \0],
  numbers   => [1, -2, 0.5, 1700000000.123456, $used_as_number],
  strings   => ['42', "caf\x{e9}", "\x{1F600}", "a\n\"b\"/"],
  object    => bless({}, 'My::Id'),
  undefined => undef,
  nested    => { b => [{}], a => {} },
};
PERL

sub encode_in_child ($hide) {
  my $code = <<"PERL";
unshift \@INC, sub { die "hidden\\n" if \$_[1] eq 'Cpanel/JSON/XS.pm' } if $hide;
require Sentry::JSON;
$Payload
binmode STDOUT;
print Sentry::JSON::encode_json(\$payload);
PERL
  open my $child, '-|', $^X, (map {"-I$_"} @INC), '-e', $code
    or die "Cannot run perl: $!";
  local $/;
  return scalar <$child>;
}

subtest 'encoding does not depend on Cpanel::JSON::XS' => sub {
  my $expected
    = '{"booleans":[true,false,true,false],"nested":{"a":{},"b":[{}]},'
    . '"numbers":[1,-2,0.5,1700000000.12346,42],"object":"abc",'
    . qq{"strings":["42","caf\xc3\xa9","\xf0\x9f\x98\x80","a\\n\\"b\\"/"],}
    . '"undefined":null}';

  is encode_in_child(1), $expected, 'JSON::PP';
  is encode_in_child(0), $expected, 'with Cpanel::JSON::XS if installed';
};

subtest 'decoding' => sub {
  is_deeply decode_json('{"a":[true,false,null,1,"é"]}'),
    { a => [true, false, undef, 1, "\x{e9}"] };
  is ref decode_json('true'), ref true, 'booleans of either decoder';
};

subtest 'booleans' => sub {
  is_deeply [map { $_ ? 1 : 0 } true, false], [1, 0];
  is encode_json([true, false]), '[true,false]';
};

done_testing;
