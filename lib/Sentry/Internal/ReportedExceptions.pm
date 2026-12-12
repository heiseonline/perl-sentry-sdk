package Sentry::Internal::ReportedExceptions;
use Sentry::Internal::Base;

use Hash::Util::FieldHash                  qw(fieldhash);
use List::Util                             qw(any);
use Scalar::Util                           qw(refaddr weaken);
use Sentry::Internal::Exception            ();
use Sentry::Internal::Process              ();
use Sentry::Internal::Stacktrace::Registry ();

# The one record of which exceptions were captured: an exception rethrown
# by the application, wrapped by a framework or logged after a capture is
# not reported again. Kept by throw (see
# Sentry::Internal::Stacktrace::Throw): a new throw of the same
# message or object is another error. A field hash: the record goes with
# the throw.
fieldhash my %Captured_in;

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_TELEMETRY,
  __PACKAGE__, sub { %Captured_in = () });

# The exception was captured: rethrowing it must not report it again. One
# captured before it is thrown (`capture_exception($e); die $e`) has no
# throw yet; its first throw is this one. What it wraps was reported with
# it. $unit is what it was reported in (e.g. the isolation scope of a
# request), held weakly.
sub mark ($class, $exception, $unit = undef) {
  Sentry::Internal::Stacktrace::Registry->record_throw($exception);
  for my $throw (Sentry::Internal::Stacktrace::Registry->throws_of($exception))
  {
    $Captured_in{$throw} = { unit => $unit };
    weaken $Captured_in{$throw}{unit} if ref $unit;
  }
  return;
}

# Whether this throw of the exception was marked; with $unit, in that unit
sub was_captured ($class, $exception, $unit = undef) {
  my $throw = Sentry::Internal::Stacktrace::Registry->throw_of($exception)
    // return !!0;
  my $captured = $Captured_in{$throw} or return !!0;
  return !!1 if !defined $unit;
  my $in = $captured->{unit};
  return !!($in && refaddr $in == refaddr $unit);
}

# Whether this throw was reported (with $unit, in that unit), also as the
# exception a wrapper was made of. Strings have no identity: only the die
# handler, recording every throw, tells one from an equal message reported
# before; without it, a recurring error would count as reported.
sub is_reported ($class, $exception, $unit = undef) {
  my $parsed = Sentry::Internal::Exception->new(thrown => $exception);
  return any {
    $class->was_captured($_, $unit)
      && (ref $_ || Sentry::Internal::Stacktrace::Registry->frames_for($_))
  } $parsed->thrown, $parsed->reported;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ReportedExceptions - Internal: which exceptions were captured

=head1 SYNOPSIS

  Sentry::Internal::ReportedExceptions->mark($error, $isolation_scope);
  return if Sentry::Internal::ReportedExceptions->is_reported($error,
    $isolation_scope);

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Records
the throws of exceptions that were captured, so that an exception is
reported once however often it is rethrown, wrapped or logged. How
integrations capture unhandled errors with it is
C<Sentry::Internal::Unhandled>.

=head2 mark, was_captured, is_reported

C<mark> records a capture of the exception's throw, in a unit (e.g. an
isolation scope) if given. C<was_captured> tells whether that throw was
marked; C<is_reported> also counts the exception a wrapper was made of, and
a string only if the die handler recorded its throw: an equal message
thrown again is a new error. Marked without a unit, an exception does not
count as reported in a unit.

If the die handler did not see a new throw of a string (e.g. code with a
C<local $SIG{__DIE__}>), it is taken for the earlier one and counts as
reported. A string captured before it was ever thrown counts as reported
for its next throw (C<capture_exception($e); die $e>). An object counts as
long as it lives, unless the die handler saw it thrown anew.

=cut
