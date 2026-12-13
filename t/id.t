use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Sentry::Internal::Id::CheckIn;
use Sentry::Internal::Id::Event;
use Sentry::Internal::Id::Session;
use Sentry::Internal::Id::Span;
use Sentry::Internal::Id::Trace;
use Scalar::Util ();
use Sentry::Internal::JSON qw(encode_json);
use Test::More;

my $UUID_V4 = qr/\A[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}\z/;

my %LENGTH = (
  'Sentry::Internal::Id::Span' => 16,
  'Sentry::Internal::Id::Trace' => 32,
  'Sentry::Internal::Id::Event' => 32,
  'Sentry::Internal::Id::CheckIn' => 32,
  'Sentry::Internal::Id::Session' => 32,
);

for my $class (sort keys %LENGTH) {
  my $length = $LENGTH{$class};
  my $hex = 'ab' x ($length / 2);

  subtest "$class->generate" => sub {
    my @ids = map { $class->generate } 1 .. 2;

    is_deeply [map { ref } @ids], [$class, $class];
    like "$ids[0]", qr/\A[0-9a-f]{$length}\z/;
    isnt "$ids[0]", "$ids[1]";
  };

  subtest "$class->parse" => sub {
    is_deeply [map { $class->parse($_)->to_string } $hex, uc $hex],
      [$hex, $hex],
      'valid, lowercased';

    my @invalid = (
      undef,
      '',
      [],
      "${hex}0",
      substr($hex, 1),
      "$hex\n",
      'g' x $length,
      "\x{FF10}" x $length, # fullwidth digit zero
    );
    is_deeply [map { $class->parse($_) } @invalid],
      [(undef) x @invalid],
      'invalid';
  };

  subtest "$class as string" => sub {
    my $id = $class->parse($hex);

    is_deeply
      [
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

subtest 'trace and span ids of zeros are invalid, as in the W3C trace context' => sub {
  is_deeply
    [
      map { $_->parse('0' x (2 * $_->BYTES)) }
        'Sentry::Internal::Id::Trace',
        'Sentry::Internal::Id::Span',
    ],
    [undef, undef];
};

subtest 'UUIDs' => sub {
  my $uuid = '83A7C03E-D0A0-4E1B-97E2-E3B18D38F244';
  my $id = Sentry::Internal::Id::CheckIn->parse($uuid);
  my @generated = map { $_->generate->to_string }
    'Sentry::Internal::Id::Event',
    'Sentry::Internal::Id::CheckIn',
    'Sentry::Internal::Id::Session';

  is_deeply
    [
      $id->to_string,
      $id->to_uuid,
      Sentry::Internal::Id::CheckIn->parse('0' x 32)->to_string,
      [
        map { $_->parse('0' x 32) }
          'Sentry::Internal::Id::Event',
          'Sentry::Internal::Id::Session',
      ],
      [map { !!/$UUID_V4/ } @generated],
      Sentry::Internal::Id::Event->from_bytes("\xff" x 16)->to_string,
      Sentry::Internal::Id::Event->parse(
        '83a7c03e-d0a04e1b97e2-e3b18d38f244',
      )->to_string,
      Sentry::Internal::Id::Event->parse(
        '83a7c03e-d0a0-4e1b-97e2e3b18d38-f244',
      ),
    ],
    [
      '83a7c03ed0a04e1b97e2e3b18d38f244',
      '83a7c03e-d0a0-4e1b-97e2-e3b18d38f244',
      '0' x 32,
      [undef, undef],
      [!!1, !!1, !!1],
      'ffffffffffff4fffbfffffffffffffff',
      '83a7c03ed0a04e1b97e2e3b18d38f244',
      undef,
    ];
};

subtest 'ids of another kind are not equal, and == dies' => sub {
  my $hex = 'ab' x 16;
  my $trace = Sentry::Internal::Id::Trace->parse($hex);
  my $event = Sentry::Internal::Id::Event->parse($hex);

  is_deeply
    [
      $trace eq $event,
      $trace eq Sentry::Internal::Id::Trace->parse($hex),
      Scalar::Util::refaddr(Sentry::Internal::Id::Trace->parse($trace)) ==
        Scalar::Util::refaddr($trace),
      eval {
        my $same = $trace == $trace;
        1;
      }
        ? 'compared'
        : $@ =~ s/ at .*//sr,
    ],
    [!!0, !!1, !!1, 'Ids are compared with eq'];
};

subtest 'from_bytes takes the length of the id only' => sub {
  my $error = eval {
    Sentry::Internal::Id::Trace->from_bytes('abc');
    1;
  }
    ? undef
    : $@;

  is $error =~ s/ at .*//sr,
    'Sentry::Internal::Id::Trace needs 16 bytes, not 3';
};

subtest 'ids are independent of rand()' => sub {
  my @ids = map {
    srand 42;
    [
      map { $_->generate->to_string }
        'Sentry::Internal::Id::Event',
        'Sentry::Internal::Id::Span',
    ];
  } 1 .. 2;

  isnt "@{ $ids[0] }", "@{ $ids[1] }";
};

done_testing;
