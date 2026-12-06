package Sentry::Internal::Util;
use Sentry::Internal::Base;

use B            ();
use Exporter     qw(import);
use List::Util   qw(any);
use Scalar::Util qw(blessed looks_like_number);
use POSIX        qw(strftime);

our @EXPORT_OK = qw(truncate trim parameterize_segment parameterize_key merge
  without_empty signal_handler rfc3339 as_sdk_io is_sdk_io is_finite_number
  described);

use constant _ELLIPSIS                => '...';
use constant _MILLISECONDS_PER_SECOND => 1000;

# At most $max characters, the last ones replaced by an ellipsis; no limit
# for 0. Numbers are left alone, as JSON encoders tell them apart from
# strings by the same flags.
sub truncate ($string, $max = 0) {
  return $string
    if !defined $string || ref $string || !$max || _is_number($string);

  return $string if length $string <= $max;

  # UTF-8 bytes (see Sentry::Internal::JSON) are cut between characters
  if (!utf8::is_utf8($string) && $string =~ /[\x80-\xff]/) {
    my $decoded = $string;
    $string = $decoded if utf8::decode($decoded);
    return $string if length $string <= $max;
  }

  return substr($string, 0, $max) if $max <= length _ELLIPSIS;
  return substr($string, 0, $max - length _ELLIPSIS) . _ELLIPSIS;
}

# Two anchored substitutions, which take linear time: an alternation like
# s/\A\s+|\s+\z//g tries \s+\z at every space, quadratic in the length
# of a run of inner spaces, and runs on attacker data (headers)
sub trim ($string) {
  return $string =~ s/\A\s+//r =~ s/\s+\z//r;
}

# Path segments or key parts that look like an id or token become "*", as
# Sentry's clustering of URL names writes them; a file extension stays
# (e.g. "*.pdf")
sub parameterize_segment ($segment) {
  my ($stem, $extension) = $segment =~ /\A(.+?)(\.[a-z][a-z0-9]{0,4})?\z/s
    or return $segment;
  return '*' . ($extension // '') if _is_identifier($stem);
  return _is_identifier($segment) ? '*' : $segment;
}

# The parts of a key or path (separated by ":" or "/") that look like an id
# or token become "*"
sub parameterize_key ($key) {
  return undef if !defined $key;
  return join '', map { parameterize_segment($_) } split m{([:/])}, $key, -1;
}

use constant _UUID =>
  qr/\A[[:xdigit:]]{8}-(?:[[:xdigit:]]{4}-){3}[[:xdigit:]]{12}\z/;
use constant _MIN_HEX_ID     => 8;     # e.g. a commit or a short hash
use constant _MIN_TOKEN      => 20;    # random tokens, e.g. of a password reset
use constant _MIN_SLUG_WORDS => 2;     # e.g. "release-notes-2024"

sub _is_identifier ($segment) {
  return 1 if $segment =~ /\A\d+\z/ || $segment =~ _UUID;
  return 0 if $segment                                   !~ /\d/;
  return 1 if length $segment >= _MIN_HEX_ID && $segment =~ /\A[[:xdigit:]]+\z/;
  return 0 if _is_slug($segment);
  return length $segment >= _MIN_TOKEN && $segment =~ /\A[\w~.%=+-]+\z/;
}

# A value as a warning or error message shows it
sub described ($value) {
  return 'undef'                            if !defined $value;
  return "'$value'"                         if !ref $value;
  return 'a ' . blessed($value) . ' object' if blessed $value;
  my $type = ref $value;
  return ($type =~ /\A[AEIOU]/ ? 'an' : 'a') . " $type reference";
}

# NaN and infinity look like numbers, too ("inf", 9**9**9); only finite
# ones equal themselves after subtracting themselves
sub is_finite_number ($value) {
  return
       defined $value
    && !ref $value
    && looks_like_number($value)
    && $value - $value == 0;
}

# Words and numbers, e.g. "release-notes-2024"; random tokens mix cases
# and digits within a piece
sub _is_slug ($segment) {
  my @pieces = split /-/, $segment, -1;
  return 0 if any { !/\A(?:[a-z]+|\d+)\z/ } @pieces;
  return _MIN_SLUG_WORDS <= grep {/\A[a-z]{2,}\z/} @pieces;
}

sub _is_number ($value) {
  my $flags = B::svref_2object(\$value)->FLAGS;
  return $flags & (B::SVp_IOK | B::SVp_NOK) && !($flags & B::SVp_POK);
}

# A copy of the hash without undefined values, empty hashes and arrays. Like
# sentry-python, which leaves out None, the SDK sends no fields it has no
# value for.
sub without_empty ($hash) {
  return { map { ($_ => $hash->{$_}) }
    grep { _has_value($hash->{$_}) } keys $hash->%* };
}

sub _has_value ($value) {
  return 0            if !defined $value;
  return !!$value->%* if ref $value eq 'HASH';
  return !!$value->@* if ref $value eq 'ARRAY';
  return 1;
}

# The code a %SIG handler names, as perl calls it: a code ref or the name
# of a subroutine (which perl qualified when it was assigned). Undef for
# none, DEFAULT, IGNORE and undefined subroutines, which perl skips.
sub signal_handler ($handler) {
  return undef    if !$handler || $handler eq 'DEFAULT' || $handler eq 'IGNORE';
  return $handler if ref $handler;

  ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no strict 'refs';
  return defined &{$handler} ? \&{$handler} : undef;
}

# The time of an epoch as Sentry's timestamps write it, in UTC with
# milliseconds
sub rfc3339 ($epoch) {
  my $milliseconds = int(($epoch - int $epoch) * _MILLISECONDS_PER_SECOND);
  return strftime('%Y-%m-%dT%H:%M:%S', gmtime $epoch)
    . sprintf('.%03dZ', $milliseconds);
}

# Set while the SDK talks to Sentry itself: integrations recording HTTP
# requests leave that I/O alone
## no critic (Variables::ProhibitPackageVars)
our $Sdk_io = 0;
## use critic

sub as_sdk_io ($cb) {
  local $Sdk_io = 1;    ## no critic (Variables::ProhibitLocalVars)
  return $cb->();
}

sub is_sdk_io () {
  return $Sdk_io;
}

sub merge ($target, $source, $key) {
  $target->{$key}
    = { ($target->{$key} // {})->%*, ($source->{$key} // {})->%* };
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Util - Internal: helper functions of the SDK

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
Truncation of strings, removal of empty values, and other helpers shared
by the SDK's modules.

=cut
