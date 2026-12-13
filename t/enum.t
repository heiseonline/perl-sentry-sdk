use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON qw(encode_json);

package Local::Color {
  use Sentry::Internal::Base 'Sentry::Internal::Enum';

  has hex => (is => 'rw');

  use constant {
    RED => __PACKAGE__->instance('red', hex => 'f00'),
    GREEN => __PACKAGE__->instance('green', hex => '0f0'),
  };
}

describe 'Sentry::Internal::Enum' => sub {
  it 'parses the strings of its instances, and nothing else' => sub {
    is_deeply
      [
        map { Local::Color->parse($_) }
          'green',
          'Green',
          '',
          undef,
          ['red'],
          Local::Color::RED,
      ],
      [Local::Color::GREEN, undef, undef, undef, undef, Local::Color::RED];
  };

  it 'has its instances in the order declared' => sub {
    is_deeply [map { [$_->value, $_->hex] } Local::Color->all],
      [[red => 'f00'], [green => '0f0']];
  };

  it 'leaves as its string' => sub {
    is encode_json({ color => Local::Color::RED }), '{"color":"red"}';
  };

  # Shared by the whole process
  it 'cannot be changed' => sub {
    ok !eval {
      Local::Color::RED->hex('000');
      1;
    };
    is Local::Color::RED->hex, 'f00';
  };

  it 'declares each value once' => sub {
    ok !eval {
      Local::Color->instance('red');
      1;
    };
    like $@, qr/Local::Color has red already/;
  };
};

runtests;
