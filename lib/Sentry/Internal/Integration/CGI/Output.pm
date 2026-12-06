package Sentry::Internal::Integration::CGI::Output;
use Sentry::Internal::Base;

use List::Util              qw(any);
use Sentry::Instrumentation qw(guarded);

# A PerlIO::via layer on a handle of bytes that shows the output to a
# callback until it returns true, and passes it on unchanged. Unlike a tie,
# the handle stays what it was: fileno, -t, syswrite and the script's own
# layers keep working. Layers the script pushes go on top: what reaches
# this one is bytes, also of :utf8 and :encoding.

# PerlIO::via passes PUSHED no arguments of the caller
my $Next;

# Of perliol.h
use constant _PERLIO_F_UTF8 => 0x8000;

# Only on handles without character layers, which this one would sit on
# top of. $reader->($output) returns true once it has read enough. Returns
# whether the layer was pushed.
sub watch ($class, $handle, $reader) {
  return !!0 if any { $_ eq 'utf8' } PerlIO::get_layers($handle);

  $Next = { reader => $reader, handle => $handle };
  my $pushed = binmode $handle, ":via($class)";
  undef $Next;
  return !!$pushed;
}

# Also when the handle is duplicated (open '>&STDOUT'): then without reader
sub PUSHED ($class, @) {
  return bless { ($Next // {})->%* }, $class;
}

sub WRITE ($self, $buffer, $fh) {
  if (my $reader = $self->{reader}) {
    guarded(sub { delete $self->{reader} if $reader->($buffer) });
  }

  # The application's separators were added already
  local ($,, $\);    ## no critic (Variables::RequireInitializationForLocalVars)
  return _keeping_errno(sub { print {$fh} $buffer }) ? length $buffer : -1;
}

# As without this layer, e.g. for $| or a flush at exit
sub FLUSH ($self, $fh) {
  return _keeping_errno(sub { $fh->flush }) ? 0 : -1;
}

# The handle PerlIO::via made of the layers below sets $! (ENOTTY) when
# first used, which perl would exit with if the script dies. Errors are
# the script's to see.
sub _keeping_errno ($cb) {
  my $errno = $! +0;
  my $ok    = $cb->();
  $! = $errno if $ok;    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return $ok;
}

# binmode without layers (:raw), e.g. before binary output, makes the
# handle binary. PerlIO::via leaves this layer's :utf8 flag set, which
# would make perl encode the bytes printed: then it pops the layer instead
# (undef), as on a duplicate, which has no reader. Layers below have no
# flag (see watch).
sub BINMODE ($self, @) {
  my $handle  = $self->{handle} or return undef;
  my @details = PerlIO::get_layers($handle, details => 1);
  return $details[-1] & _PERLIO_F_UTF8 ? undef : 0;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Integration::CGI::Output - Internal: reads what a CGI script prints

=head1 DESCRIPTION

Internal, for L<Sentry::Integration::CGI>. A L<PerlIO::via> layer that
shows the output of a handle to a callback and passes it on unchanged.

=head1 METHODS

=head2 watch

  Sentry::Internal::Integration::CGI::Output->watch(\*STDOUT, sub ($output) {
    ...;    # true once done
  });

=head2 PUSHED

=head2 WRITE

=head2 FLUSH

The methods of L<PerlIO::via>.

=cut
