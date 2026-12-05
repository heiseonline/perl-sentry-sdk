package Sentry::Util;
use Sentry::Base;

use B              ();
use Exporter       qw(import);
use List::Util     qw(any);
use Scalar::Util   qw(looks_like_number);
use POSIX          qw(strftime);
use Sentry::Logger qw(logger);

our @EXPORT_OK
  = qw(uuid4 truncate trim parameterize_segment parameterize_key merge random
  random_hex
  without_empty signal_handler at_exit is_exiting
  rfc3339 as_sdk_io is_sdk_io is_finite_number);

use constant _URANDOM                 => '/dev/urandom';
use constant _BYTE_VALUES             => 256;
use constant _UUID_BYTES              => 16;
use constant _STAT_RDEV               => 6;
use constant _ELLIPSIS                => '...';
use constant _MILLISECONDS_PER_SECOND => 1000;

# [index, mask, bits] of the bytes holding the version (4) and the variant
# (RFC 4122) of a UUID
use constant _UUID_V4_BITS => ([6, 0x0f, 0x40], [8, 0x3f, 0x80]);

# $kind: what the id is for (event, check_in, session), so that
# reproducible ids (Sentry::Test::Ids) count each kind on its own
sub uuid4 ($kind = 'event') {
  return uuid4_of(_id_bytes($kind, _UUID_BYTES));
}

# The UUID (version 4) of 16 bytes
sub uuid4_of ($bytes) {
  my @bytes = unpack 'C*', $bytes;
  for my $bits (_UUID_V4_BITS) {
    my ($index, $mask, $set) = $bits->@*;
    $bytes[$index] = $bytes[$index] & $mask | $set;
  }
  return unpack 'H*', pack 'C*', @bytes;
}

# The process that last seeded rand(). Not 0: reseeding in the process that
# loads us would destroy an srand() of the application.
my $Seeded_pid = $$;

# rand(), but forked workers don't repeat the sequence of their parent (and
# with it its sampling decisions)
sub random () {
  if ($Seeded_pid != $$) {
    srand();
    $Seeded_pid = $$;
  }

  return rand;
}

# Trace and span ids must be fully random (uuid4 has fixed version bits) and
# unpredictable: rand() reveals its seed after a few outputs, so one sent id
# would tell all later ones
sub random_hex ($length, $kind) {
  return substr unpack('H*', _id_bytes($kind, ($length + 1) >> 1)), 0, $length;
}

# Where ids come from: random bytes, unless a test made them reproducible
# with use_id_source. Held weakly, like the source of Sentry::Clock.
my $Id_source;

sub id_source () {
  return $Id_source;
}

sub use_id_source ($source) {
  my $previous = $Id_source;
  $Id_source = $source;
  Scalar::Util::weaken($Id_source) if ref $Id_source;
  return $previous;
}

sub _id_bytes ($kind, $length) {
  return $Id_source
    ? $Id_source->id_bytes($kind, $length)
    : _random_bytes($length);
}

sub _random_bytes ($length) {
  return _urandom_bytes($length) // pack 'C*',
    map { int(random() * _BYTE_VALUES) } 1 .. $length;
}

# Read unbuffered, so that forked processes share no bytes read ahead. The
# handle is kept: opening it per id costs more than the read. Systems without
# /dev/urandom (Windows) get rand().
{
  my $urandom;
  my $device;

  sub _urandom_bytes ($length) {
    return undef if !-e _URANDOM;

    # A second attempt for a handle closed behind our back (daemonizing).
    # Its descriptor may since belong to another file, e.g. /dev/null.
    for (1 .. 2) {
      undef $urandom if $urandom && !_is_device($urandom, $device);
      if (!$urandom) {
        open $urandom, '<:raw', _URANDOM or last;    ## no critic (InputOutput::RequireBriefOpen)
        $device = (stat $urandom)[_STAT_RDEV];
      }

      my $bytes;
      my $read = sysread $urandom, $bytes, $length;
      return $bytes if ($read // 0) == $length;
      undef $urandom;
    }

    logger->warn('Cannot read ' . _URANDOM . ", ids are predictable: $!",
      __PACKAGE__);
    return undef;
  }
}

sub _is_device ($handle, $device) {
  return 0 if !defined fileno $handle;
  my @stat = stat $handle;
  return @stat && -c _ && $stat[_STAT_RDEV] == $device;
}

# At most $max characters, the last ones replaced by an ellipsis; no limit
# for 0. Numbers are left alone, as JSON encoders tell them apart from
# strings by the same flags.
sub truncate ($string, $max = 0) {
  return $string
    if !defined $string || ref $string || !$max || _is_number($string);

  return $string if length $string <= $max;

  # UTF-8 bytes (see Sentry::JSON) are cut between characters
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

# Whether the SDK is sending what is pending at exit (see Sentry::SDK's END
# block): the application has ended, its callbacks must not run anymore
## no critic (Variables::ProhibitPackageVars)
our $Exiting = 0;
## use critic

sub at_exit ($cb) {
  local $Exiting = 1;    ## no critic (Variables::ProhibitLocalVars)
  return $cb->();
}

sub is_exiting () {
  return $Exiting;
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

Sentry::Util - Internal: helper functions of the SDK

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. UUIDs,
random numbers and ids that differ in forked processes, truncation of
strings, removal of empty values, and other helpers shared by the SDK's
modules.

=cut
