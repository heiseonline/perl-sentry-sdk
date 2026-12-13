package Sentry::Internal::Random;
use Sentry::Internal::Base;

use Exporter qw(import);
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Process ();
use Sentry::Internal::Try qw(try_catch);

our @EXPORT_OK = qw(random random_bytes);

use constant _BYTE_VALUES => 256;
use constant _STAT_RDEV => 6;

# Forked workers must not repeat the sequence of their parent (and with it
# its sampling decisions). Only in a child, and only when the SDK draws:
# reseeding earlier would destroy an srand() of the application.
my $Reseed = false;
Sentry::Internal::Process->register_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__,
  sub { $Reseed = true },

  # A program just started has nothing to reseed; a child that did not draw
  # yet keeps its reseed
  tests => sub {},
);

sub random() {
  Sentry::Internal::Process->detect_fork;
  if ($Reseed) {
    srand();
    $Reseed = false;
  }
  return rand;
}

# Unpredictable: rand() reveals its seed after a few outputs, so one id
# sent would tell all later ones
sub random_bytes($length) {
  return (
    _urandom_bytes($length) //
    pack 'C*', map { int(random() * _BYTE_VALUES) } 1 .. $length
  );
}

# Read unbuffered, so that forked processes share no bytes read ahead. The
# handle is kept: opening it per id costs more than the read. Systems without
# /dev/urandom (Windows) get rand().
{
  my $path = '/dev/urandom';
  my $urandom;
  my $device;

  sub _urandom_bytes($length) {
    return undef if !-e $path;

    # A second attempt for a handle closed behind our back (daemonizing).
    # Its descriptor may since belong to another file, e.g. /dev/null.
    for (1 .. 2) {
      undef $urandom if $urandom && !_is_device($urandom, $device);
      if (!$urandom) {
        open $urandom, '<:raw', $path or last; ## no critic (InputOutput::RequireBriefOpen)
        $device = (stat $urandom)[_STAT_RDEV];
      }

      my $bytes;
      my $read = sysread $urandom, $bytes, $length;
      return $bytes if ($read // 0) == $length;
      undef $urandom;
    }

    logger->warn("Cannot read $path, ids are predictable: $!", __PACKAGE__);
    return undef;
  }

  sub with_device($other, $code) {
    my @saved = ($path, $urandom, $device);
    ($path, $urandom) = ($other, undef);
    my @failure;
    my @result = try_catch($code, sub ($error) {
      @failure = ($error);
      ();
    });
    ($path, $urandom, $device) = @saved;
    die $failure[0] if @failure;
    return wantarray ? @result : $result[-1];
  }
}

sub _is_device($handle, $device) {
  return false if !defined fileno $handle;
  my @stat = stat $handle;
  return @stat && -c _ && $stat[_STAT_RDEV] == $device;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Random - Internal: random numbers and bytes that differ in forked processes

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head1 FUNCTIONS

=head2 random

A number from 0 to below 1, as C<rand>, for sampling and jitter. A forked
process draws other numbers than its parent; an C<srand> of the
application is kept until then.

=head2 random_bytes

  my $bytes = random_bytes($length);

Unpredictable bytes from F</dev/urandom>, or of C<rand> where there is
none. Ids take theirs from L<Sentry::Internal::Id>, which tests can make
reproducible.

=head1 FOR TESTS

=head2 with_device

  my $bytes = Sentry::Internal::Random::with_device('/nonexistent', sub {
    random_bytes(8);
  });

Runs the code with C<random_bytes> reading the given file instead of
F</dev/urandom>, and returns what it returns.

=cut
