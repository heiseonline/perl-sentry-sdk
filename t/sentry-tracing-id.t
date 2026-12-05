use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Sentry::JSON qw(encode_json);
use Sentry::Tracing::SpanId;
use Sentry::Tracing::TraceId;
use Test::More;

my %LENGTH
  = ('Sentry::Tracing::SpanId' => 16, 'Sentry::Tracing::TraceId' => 32);

for my $class (sort keys %LENGTH) {
  my $length = $LENGTH{$class};
  my $hex    = 'ab' x ($length / 2);

  subtest "$class->generate" => sub {
    my @ids = map { $class->generate } 1 .. 2;

    is_deeply [map {ref} @ids], [$class, $class];
    like "$ids[0]", qr/\A[0-9a-f]{$length}\z/;
    isnt "$ids[0]", "$ids[1]";
  };

  subtest "$class->parse" => sub {
    is_deeply [map { $class->parse($_)->to_string } $hex, uc $hex],
      [$hex, $hex], 'valid, lowercased';

    my @invalid = (
      undef, '', [], "${hex}0", substr($hex, 1), "$hex\n", 'g' x $length,
      "\x{FF10}" x $length,    # fullwidth digit zero
      '0' x $length,           # invalid in W3C trace context
    );
    is_deeply [map { $class->parse($_) } @invalid], [(undef) x @invalid],
      'invalid';
  };

  subtest "$class as string" => sub {
    my $id = $class->parse($hex);

    is_deeply [
      "$id",
      $id->to_string,
      $id->TO_JSON,
      encode_json({ id => $id }),
      $id eq $hex,
      $hex eq $id,
      $id eq $class->parse($hex),
      $id ne 'other',
      ],
      [$hex, $hex, $hex, qq({"id":"$hex"}), 1, 1, 1, 1];
  };
}

done_testing;
