use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Tracing::SpanSize qw(estimated_bytes);

# See property-span-size.t for what holds of every span
describe 'estimated_bytes()' => sub {
  my $empty = estimated_bytes({ name => '', attributes => {} });
  my $attribute =
    estimated_bytes({
      name => '',
      attributes => { '' => { type => 'string', value => '' } },
    }) - $empty;
  my $element =
    estimated_bytes({
      name => '',
      attributes => { '' => { type => 'array', value => [''] } },
    }) -
    $empty -
    $attribute;
  my $link =
    estimated_bytes({ name => '', attributes => {}, links => [{}] }) - $empty;

  # Text as JSON takes it in UTF-8: escaped quotes and backslashes 2
  # bytes, control characters 6, bytes beyond ASCII 2 (as if Latin-1)
  it 'counts the bytes of text as JSON encodes it' => sub {
    my $span = {
      name => "GET /caf\x{e9}",
      attributes => {
        bytes => { type => 'string', value => "caf\xc3\xa9" },
        latin1 => { type => 'string', value => "\xe9t\xe9" },
        escaped => { type => 'string', value => qq{"\\\n\x01} },
        count => { type => 'integer', value => 12345 },
        list => { type => 'array', value => ["\x{1f600}", 'ab'] },
      },
      links => [
        { attributes => { "k\x{e9}" => { type => 'integer', value => 7 } } },
      ],
    };
    is estimated_bytes($span) - $empty - 6 * $attribute - 2 * $element - $link,
      10 + (5 + 7) + (6 + 5) + (7 + 12) + (5 + 5) + (4 + 4 + 2) + (3 + 1);
  };

  it 'counts nothing but the overhead of what has no value' => sub {
    my $span = {
      name => undef,
      attributes => {
        none => { type => 'string', value => undef },
        list => { type => 'array', value => [undef] },
      },
      links => [{}],
    };
    is estimated_bytes($span) - $empty - 2 * $attribute - $element - $link,
      4 + 4;
  };
};

runtests;
