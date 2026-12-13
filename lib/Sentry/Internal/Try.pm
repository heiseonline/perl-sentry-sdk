package Sentry::Internal::Try;
use Sentry::Internal::Base;

use Exporter qw(import);

# Its wrappers sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(try_catch);

# Instead of Try::Tiny, until perl's own try/catch (stable since 5.40) is
# available to all supported perls.
#
# The code may be the application's (hooks, callbacks): it sees the $@ of
# its caller, as it would without the SDK. The caller's $@ survives, as
# with Try::Tiny.
sub try_catch($try, $catch) {
  my $context = wantarray;
  my ($failed, $error, @result);
  {
    local $@ = $@;
    my $errsv = $@;
    $failed =
      !eval {
        $@ = $errsv; ## no critic (Variables::RequireLocalizedPunctuationVars)
        if ($context) {
          @result = $try->();
        } elsif (defined $context) {
          $result[0] = $try->();
        } else {
          $try->();
        }
        1;
      };
    $error = $@;
  }
  return $catch->($error) if $failed;
  return $context ? @result : $result[0];
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Try - Internal: catches exceptions without touching $@

=head1 SYNOPSIS

  use Sentry::Internal::Try qw(try_catch);

  my $value = try_catch(sub { risky() }, sub ($error) { fallback($error) });

=head1 DESCRIPTION

Internal.

=head2 try_catch

Calls the first code ref in the caller's context and returns its result.
If it dies, returns what the second one returns for the error instead.
Both see the caller's C<$@>, which stays as it was.

=cut
