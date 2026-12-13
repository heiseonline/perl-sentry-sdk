package Sentry::Internal::Parameterize;
use Sentry::Internal::Base;

use Exporter qw(import);
use List::Util qw(any min);

our @EXPORT_OK = qw(
  parameterize_segment parameterize_key without_mail_addresses is_mail_address
);

# Path segments or key parts that look like an id or token become "*", as
# Sentry's clustering of URL names writes them; a file extension stays
# (e.g. "*.pdf"). Parts joined by these are judged one by one: credentials
# ("<id>:<token>"), matrix parameters (";jsessionid=<token>"), custom
# methods ("<id>:download"), lists of ids, hashes ("uid=>42"). Parts
# $keeps returns true for stay.
use constant _SEPARATOR => qr/(\s*=>\s*|[:;,=|])/;

sub parameterize_segment($segment, $keeps = undef) {
  my @parts = split _SEPARATOR, $segment, -1;
  return '*' if @parts > 1 && _is_joined_token(@parts);
  return join '',
    map { $keeps && $keeps->($_) ? $_ : _parameterize_part($_) } @parts;
}

# The parts of a key or path that look like an id or token become "*".
# Keys often hold JSON, also escaped ("\/", "\""): its quotes, brackets
# and braces separate the parts as "/" does.
sub parameterize_key ($key) {
  return undef if !defined $key;
  return $key =~ s{([^/\\"\[\]{}]+)}{parameterize_segment($1)}ger;
}

# Mail addresses in a segment become "*", ids and tokens stay: personal
# data, also in URLs that otherwise keep what they hold
sub without_mail_addresses ($segment) {
  return join '', map { is_mail_address($_) ? '*' : $_ } split _SEPARATOR,
    $segment, -1;
}

# A mail address ends like a file name ("jane@example.org"): no extension
sub _parameterize_part ($part) {
  return '*' if is_mail_address($part);
  my ($stem, $extension) = $part =~ /\A(.+?)(\.[a-z][a-z0-9]{0,4})?\z/s
    or return $part;
  my $masked = _with_token_masked($stem);
  return $masked . ($extension // '') if $masked ne $stem;
  return _is_identifier($part) ? '*' : $part;
}

# Escaped or not; a domain with a top-level domain, as handles of social
# networks ("@jane") and local names ("jane@localhost") are no addresses,
# nor are file names of resolutions and versions ("logo@2x.png",
# "app@v2.js")
use constant _MAIL_ADDRESS => qr{
  \A[^\s/@]+?(?:@|%40)
  (?![\d.]+x\.|v\d+\.)
  (?:[[:alnum:]][[:alnum:]-]*\.)+[[:alpha:]]{2,}\z
}xi;

sub is_mail_address ($part) {
  return $part =~ _MAIL_ADDRESS;
}

use constant _UUID =>
  qr/\A[[:xdigit:]]{8}-(?:[[:xdigit:]]{4}-){3}[[:xdigit:]]{12}\z/;
use constant _MIN_HEX_ID      => 8;    # e.g. a commit or a short hash
use constant _MIN_TOKEN       => 20;   # random tokens, e.g. of a password reset
use constant _MIN_SLUG_WORDS  => 2;    # e.g. "release-notes-2024"
use constant _MIN_SHORT_TOKEN => 8;    # e.g. "Xk3pQ9zT"

# A word of a name; pieces of a token are often as short as two letters
# ("Xq-ab-k3Jd9mZr2wQe7Lp5Vn8")
use constant _WORD => qr/\A(?=[A-Za-z]{3})(?:[A-Z]?[a-z]+|[A-Z]+)\z/;

# What stays before a token that is one as a whole by itself: words of
# fewer letters or in upper case are as likely its first characters. A
# token starting with such a word keeps it (about 1 in 700 random ones).
use constant _NAME => qr/\A(?:[A-Za-z][a-z]{3,}[_-])+\z/;

# Names have few words; looking further would take quadratic time on long
# parts (e.g. of a request's path)
use constant _MAX_NAME_PIECES => 8;

sub _is_identifier ($segment) {
  return true if $segment =~ /\A\d+\z/ || $segment =~ _UUID;
  return false if $segment !~ /\d/;
  return true
    if length $segment >= _MIN_HEX_ID && $segment =~ /\A[[:xdigit:]]+\z/;
  return false if _is_slug($segment);
  return length $segment >= _MIN_TOKEN && $segment =~ /\A[\w~.%=+-]+\z/;
}

# Random tokens switch between upper case, lower case and digits at about
# every second character, names about once a word: a capital starting a
# word after a lower-case letter is one switch, the lower case after it
# none. One switch in three pairs of characters tells most tokens of 8
# characters (about 5 of 6) from names; names of short words
# ("getIdByKey") or with digits between letters ("IPv6Addr") look random,
# so only a token after a name is judged so.
use constant _MAX_PAIRS_PER_SWITCH => 3;

sub _looks_random ($token) {
  return false
    if length $token < _MIN_SHORT_TOKEN || $token !~ /\A[A-Za-z0-9_-]+\z/;
  my $switches =()= $token =~ m{
      (?<=[a-z])(?=[A-Z0-9])
    | (?<=[0-9])(?=[A-Za-z])
    | (?<=[A-Z])(?=[0-9])
    | (?<=[A-Z]{2})(?=[a-z])
  }xg;
  my $pairs =()= $token =~ /(?<=[A-Za-z0-9])(?=[A-Za-z0-9])/g;
  return $pairs && $switches * _MAX_PAIRS_PER_SWITCH >= $pairs;
}

# An id or token, also after a name ("notify_Xk3pQ9zT" becomes
# "notify_*"). A token may hold "_" and "-" itself, as URL-safe Base64
# does: it is the longest rest looking like one that starts at a piece
# that is no word. After a name it needs 8 characters (shorter numbers
# rather name a version: "utf-8", "x86_64") and may look random.
sub _with_token_masked ($name) {
  return $name if _is_slug($name);
  return '*'   if $name =~ /\A\d+\z/ || $name =~ _UUID;

  my $whole  = _is_identifier($name);
  my @pieces = split /[_-]/, $name, -1;
  my $at     = 0;
  for my $piece (@pieces[0 .. min($#pieces, _MAX_NAME_PIECES - 1)]) {
    my $prefix = substr $name, 0, $at;
    return !$whole || $prefix =~ _NAME ? "$prefix*" : '*'
      if $piece !~ _WORD && _is_token_after($prefix, substr $name, $at);
    $at += length($piece) + 1;
  }
  return $whole ? '*' : $name;
}

# A part on its own by the rules of _is_identifier; after a name (not just
# separators) also a short random one
sub _is_token_after ($prefix, $token) {
  return _is_identifier($token) if $prefix eq '';
  return
       $prefix =~ /[A-Za-z]/
    && length $token >= _MIN_SHORT_TOKEN
    && (_is_identifier($token) || _looks_random($token));
}

# Words and numbers, e.g. "release-notes-2024"; random tokens mix cases
# and digits within a piece
sub _is_slug ($segment) {
  my @pieces = split /-/, $segment, -1;
  return false if any { !/\A(?:[a-z]+|\d+)\z/ } @pieces;
  return _MIN_SLUG_WORDS <= grep {/\A[a-z]{2,}\z/} @pieces;
}

# A token split into parts too short to be one each (e.g.
# "a1B2c3D4e5:F6g7H8i9J0kL"): as long as one, a part mixing cases and
# digits as random tokens do, and no part a word or slug (index names like
# "logs-2024.12.07" are lower case)
sub _is_joined_token (@parts) {
  my $joined = join '', @parts;
  return false if length $joined < _MIN_TOKEN || $joined !~ /\A[\w~.%+:;,=|-]+\z/;
  return false if !any { /[[:upper:]]/ && /[[:lower:]]/ && /\d/ } @parts;
  return !any { /\A[[:alpha:]]+\z/ || _is_slug($_) } @parts;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Parameterize - Internal: ids in names become "*"

=head1 SYNOPSIS

  use Sentry::Internal::Parameterize qw(parameterize_segment parameterize_key);

  parameterize_segment('3f9a1c2b.pdf');        # '*.pdf'
  parameterize_segment('42:3f9a1c2b:edit');    # '*:*:edit'
  parameterize_key('session:12345:cart');      # 'session:*:cart'

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Names of
spans and transactions must not hold ids: each would be a group of its
own. Parts that look like an id or token (numbers, UUIDs, hex strings of
8 digits or more, long random tokens; not words joined by C<->) or a mail
address become C<*>, as Sentry's clustering writes them. So does an id or
token after a name joined by C<_> or C<->, there also a short one switching
between upper case, lower case and digits as random tokens do:
C<notify_Xk3pQ9zT> becomes C<notify_*>.

=head1 FUNCTIONS

=head2 parameterize_segment

A segment of a path, C<*> if it looks like an id; a file extension stays.
Parts joined by C<:>, C<;>, C<,>, C<=>, C<< => >> or C<|> are judged one
by one, unless they make up a token together. The parts an optional code
ref returns true for stay.

=head2 without_mail_addresses

A segment of a path with the mail addresses in it (also escaped, C<%40>)
replaced by C<*>.

=head2 is_mail_address

Whether a value is a mail address, also escaped (C<%40>); handles
(C<@jane>), local names (C<jane@localhost>) and file names
(C<logo@2x.png>) are not.

=head2 parameterize_key

A key or path with each segment parameterized as by L</parameterize_segment>.
Segments end at C</>, at backslashes and at the quotes, brackets and
braces of JSON.

=cut
