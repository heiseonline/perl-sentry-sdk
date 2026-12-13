use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(characters for_all same);
use Sentry::Internal::Text qw(truncate);

# Strings are cut by characters, UTF-8 bytes too: see the examples in
# text.t

describe 'truncate()' => sub {
  it 'cuts to at most $max characters, keeping a prefix' => sub {
    for_all 'prefix',
      sub ($random) { ($random->text, $random->between(1, 40)) },
      sub ($string, $max) {
        my $cut = characters(truncate($string, $max));
        my $whole = characters($string);
        return same $cut, $whole if length $whole <= $max;
        my $kept = $max > 3 ? $max - 3 : $max;
        same $cut, substr($whole, 0, $kept) . ($max > 3 ? '...' : '');
      };
  };

  it 'never cuts a character of UTF-8 bytes' => sub {
    for_all 'whole characters',
      sub ($random) {
        my $text = $random->string([
          [0x20, 0x7e],
          [0xa0, 0x2fff],
          [0x1f300, 0x1f6ff],
        ]);
        utf8::encode($text);
        ($text, $random->between(4, 40));
      },
      sub ($bytes, $max) {
        my $kept = truncate($bytes, $max) =~ s/\.\.\.\z//r;
        utf8::encode($kept) if utf8::is_utf8($kept);
        my $decoded = $kept;
        index($bytes, $kept) == 0 && utf8::decode($decoded);
      };
  };
};

runtests;
