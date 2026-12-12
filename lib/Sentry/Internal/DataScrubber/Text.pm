package Sentry::Internal::DataScrubber::Text;
use Sentry::Internal::Base;

use MIME::Base64                             qw(decode_base64);
use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Internal::DataScrubber::Url      ();
use Sentry::Internal::URL                    ();

# Credentials recognized by their form in any text: URLs (for their user
# info, query and fragment), DBI data sources, the values of authorization
# headers and private keys. Each starts at a fixed string or after a word
# boundary, possessively matched: a match is tried at few places, each
# regex takes linear time.
use constant _URL_IN_TEXT =>
  qr{(?<![\w+.-])[[:alpha:]][\w+.-]*+://[^\s"'<>`]++};
use constant _DBI_DSN => qr{(?<![\w:])dbi:\w++:[^\s"'<>`]*+}i;

# A token, not a word of prose ("bearer token"): with a digit or another
# character words have not, an upper case letter after lower case ones
# (eyJ... of JWTs) or long. Only on its line.
use constant _BEARER => qr{
  (?<![\w-])((?i:bearer)[ \t]++)
  (?=[[:alpha:]]*+[\d.~+/_-]|[[:upper:]]?+[[:lower:]]++[[:upper:]]
    |[[:alpha:]]{16})
  [\w.~+/-]++=*+
}x;
use constant _BASIC => qr{(?<![\w-])(basic[ \t]++)([[:alnum:]+/]++=*+)}i;

# Cut ones too: the end may be beyond the length of the value. Up to three
# words before PRIVATE KEY: RSA, EC, OPENSSH, ENCRYPTED, PGP ... BLOCK
use constant _KEY_LABEL => qr{(?:[A-Z0-9]++\ ){0,3}PRIVATE\ KEY(?:\ BLOCK)?};
use constant _PRIVATE_KEY => qr{
  (-----BEGIN\ ${\_KEY_LABEL}-----)
  (.*?)
  (-----END\ ${\_KEY_LABEL}-----|\z)
}xs;

# For any text, e.g. a variable, a log message or a source line: URLs in
# it lose user info and the values of sensitive parameters, so do DBI data
# sources; bearer tokens and basic credentials become "[Filtered]", and so
# does each line of a private key (the lines stay, for source context)
sub scrubbed ($scrubber, $text) {
  # Cheap tests first: most values hold none of these
  my $has_url  = index($text, '://') >= 0 && $text =~ /[@?#]/;
  my $has_key  = index($text, '-----BEGIN') >= 0;
  my $has_word = $text =~ /b(?:earer|asic)|dbi:/i;
  return $text if !$has_url && !$has_key && !$has_word;

  $text =~ s{${\_PRIVATE_KEY}}{_with_filtered_lines($1, $2, $3)}ge if $has_key;
  $text =~ s{${\_URL_IN_TEXT}}{_url_in_text($scrubber, ${^MATCH})}gep
    if $has_url;
  if ($has_word) {
    $text =~ s{${\_DBI_DSN}}{_data_source($scrubber, ${^MATCH})}gep;
    $text =~ s{${\_BEARER}}{$1${\FILTERED}}g;
    $text
      =~ s{${\_BASIC}}{_is_basic_credential($2) ? $1 . FILTERED : ${^MATCH}}gep;
  }
  return $text;
}

sub _with_filtered_lines ($begin, $lines, $end) {
  return $begin . ($lines =~ s/[^\r\n]+/${\FILTERED}/gr) . $end;
}

# Like url(), but text keeps what it can: a fragment that holds no
# parameters (a route of a single-page application) and the punctuation
# after the URL. Most URLs have nothing to scrub: not parsed.
sub _url_in_text ($scrubber, $url) {
  return $url if $url !~ /[@?#]/;
  ($url, my $punctuation) = _split_punctuation($url);
  my $parsed = Sentry::Internal::URL->parse($url);
  return $parsed->clone(
    userinfo => undef,
    query    => Sentry::Internal::DataScrubber::Url::query($scrubber, $parsed),
    fragment => Sentry::Internal::DataScrubber::Url::fragment(
      $scrubber, $parsed->fragment
    ),
    )->to_string
    . $punctuation;
}

# dbi:Pg:dbname=app;password=...: the attributes are pairs
sub _data_source ($scrubber, $dsn) {
  ($dsn, my $punctuation) = _split_punctuation($dsn);
  return (
    $dsn =~ s{(?<=[:;])([\w.-]++)=([^;]*+)}{
    $scrubber->is_sensitive($1) ? "$1=${\FILTERED}" : ${^MATCH}
  }gepr
  ) . $punctuation;
}

# The punctuation ending a sentence or parenthesis after a URL, apart. A
# closing bracket the URL opened is its own, e.g. of [Filtered] or
# Wikipedia's A_(b).
use constant _OPENING => { ')' => '(', ']' => '[', '}' => '{' };

sub _split_punctuation ($string) {
  my ($text, $punctuation)
    = $string =~ /\A(.*?)((?<![).,;:!?\]}])[).,;:!?\]}]*+)\z/s;
  while ($punctuation =~ /\A([)\]}])/) {
    my ($close, $open) = ($1, _OPENING->{$1});
    last if _count($text, $open) <= _count($text, $close);
    $text .= $close;
    substr $punctuation, 0, 1, '';
  }
  return ($text, $punctuation);
}

sub _count ($text, $char) {
  return scalar(() = $text =~ /\Q$char\E/g);
}

# A string literal of Perl (also in templates and JSON), up to the end of
# its line if it does not end there: '...', "...", q(...), qq{...} ...
# Its opening, its content and its end (if any) are captured. Without the
# nesting brackets of Perl: no literal holds its own opening delimiter, so
# that literals in literals are as deep as there are kinds.
use constant _LITERAL => do {
  my %closing = ('(' => ')', '{' => '}', '[' => ']', '<' => '>');
  my $quoted  = sub ($prefix, $open) {
    my ($o, $c) = map {quotemeta} $open, $closing{$open} // $open;
    return "($prefix$o)((?:[^$o$c\\\\\\n]++|\\\\.)*+)($c?)";
  };
  my @literals = (
    (map { $quoted->('',        $_) } q{'}, q{"}),
    (map { $quoted->('qq?\s*+', $_) } '(', '{', '[', '<', '/', '|', '!'),
  );
  qr{(?|${\ join '|', @literals})};
};

# A literal assigned to a name: name = '...', name => "...", "name": "...",
# name //= '...'
use constant _ASSIGNED_LITERAL => qr{
  (?<![\w-]) (-{0,2}[[:alpha:]_][\w-]*+)
  (['"]?\}?\s*+(?:=>|(?:\|\||//|\.)?=(?![=~])|:(?!:))\s*+)
  (${\_LITERAL})
}x;

# Hard-coded credentials in source code, as sent in the source lines of
# stack traces: literals assigned to sensitive names, and what text()
# finds. The lines stay as many as they are.
sub masked_literals ($scrubber, $code) {
  return $code =~ s{${\_ASSIGNED_LITERAL}}{
    my ($name, $separator, $literal, $open, $content, $close)
      = ($1, $2, $3, $4, $5, $6);
    $name . $separator
      . (!$scrubber->is_sensitive($name) ? masked_literals($scrubber, $literal)
      : length $content                  ? $open . FILTERED . $close
      :                                    $literal)
  }ger;
}

# Base64 of "user:password", not a word that happens to be Base64
sub _is_basic_credential ($base64) {
  my $decoded = decode_base64($base64);
  return utf8::decode($decoded)
    && $decoded =~ /\A[^\x00-\x1f\x7f]*:[^\x00-\x1f\x7f]*\z/;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataScrubber::Text - Internal: credentials in text and code

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Finds
credentials by their form in any text (URLs, DBI data sources,
authorization header values, private keys) for
L<Sentry::DataScrubber/"text">, and literals assigned to sensitive names
in source code for L<Sentry::DataScrubber/"source_code">. The scrubber
passed in decides which names are sensitive.

=head1 FUNCTIONS

=head2 scrubbed

  my $text = Sentry::Internal::DataScrubber::Text::scrubbed($scrubber, $text);

The text with its credentials filtered; a defined, unreferenced string.

=head2 masked_literals

  my $code = Sentry::Internal::DataScrubber::Text::masked_literals($scrubber, $code);

The code with the literals assigned to sensitive names filtered.

=cut
