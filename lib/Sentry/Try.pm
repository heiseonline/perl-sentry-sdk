package Sentry::Try;
use Sentry::Base;

use Exporter qw(import);

# Its wrappers sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(attempt try_catch try_wrapped);

# Instead of Try::Tiny, until perl's own try/catch (stable since 5.40) is
# available to all supported perls.
#
# The SDK is invisible in $@: code it runs, its own or the application's,
# sees the $@ of its caller, as it would without the SDK. Afterwards, the
# SDK's own code (try_catch) leaves the caller's $@ as it was, while code
# of the application the SDK wraps (try_wrapped, attempt) leaves what it
# left, as if it had been called directly. A die is caught with the $@ of
# before.

# Calls $code in $context (wantarray of the caller) as code of the
# application. Returns whether it died, the error and its result.
sub attempt ($code, $context) {
  my $errsv = $@;
  my @result;
  my $ok = eval {
    $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
    if    ($context)         { @result = $code->() }
    elsif (defined $context) { $result[0] = $code->() }
    else                     { $code->() }
    $errsv = $@;
    1;
  };
  my $error = $ok ? undef : $@;
  $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return (!$ok, $error, @result);
}

# Not by attempt: Sentry::Stacktrace::Registry tells a rethrow from a
# catch block by the eval of the try block in the frame of the function
# that calls the catch block
sub try_catch ($try, $catch) {
  my $context = wantarray;
  my ($failed, $error, @result);
  {
    local $@ = $@;
    my $errsv = $@;
    $failed = !eval {
      $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
      if    ($context)         { @result = $try->() }
      elsif (defined $context) { $result[0] = $try->() }
      else                     { $try->() }
      1;
    };
    $error = $@;
  }
  return $catch->($error) if $failed;
  return $context ? @result : $result[0];
}

sub try_wrapped ($try, $catch) {
  my $context = wantarray;
  my $errsv   = $@;
  my @result;
  my $failed = !eval {
    $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
    if    ($context)         { @result = $try->() }
    elsif (defined $context) { $result[0] = $try->() }
    else                     { $try->() }
    $errsv = $@;
    1;
  };
  my $error = $@;
  $@ = $errsv;    ## no critic (Variables::RequireLocalizedPunctuationVars)
  return $catch->($error) if $failed;
  return $context ? @result : $result[0];
}

1;

=encoding utf8

=head1 NAME

Sentry::Try - Internal: catches exceptions, leaving $@ as without the SDK

=head1 SYNOPSIS

  use Sentry::Try qw(try_catch try_wrapped);

  my $value = try_catch(sub { risky() }, sub ($error) { fallback($error) });

  return try_wrapped(sub { $orig->(@args) },
    sub ($error) { record($error); die $error });

=head1 DESCRIPTION

Internal. The code these functions run sees the C<$@> of their caller, as
it would without the SDK.

=head2 try_catch

Calls the first code ref in the caller's context and returns its result.
If it dies, returns what the second one returns for the error instead. The
caller's C<$@> stays as it was: for the SDK's own code.

=head2 try_wrapped

Like L</try_catch>, for code of the application the SDK wraps: what it
leaves in C<$@> stays, as if it had been called directly. If it dies, the
second code ref sees C<$@> as it was before.

=head2 attempt

  my ($failed, $error, @result) = attempt($code, wantarray);

Calls C<$code> as L</try_wrapped> does, in the given context, and returns
whether it died, the error and its result.

=cut
