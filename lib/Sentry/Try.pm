package Sentry::Try;
use Sentry::Base;

use Exporter qw(import);

# Its wrappers sit between the application and the code it calls: croak and
# confess report the application's frames, as without the SDK
Sentry::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(try_catch);

# Instead of Try::Tiny, until perl's own try/catch (stable since 5.40) is
# available to all supported perls
sub try_catch ($try, $catch) {
  my $context = wantarray;
  my ($failed, $error, @result);
  {
    # The caller's $@ survives, as with Try::Tiny
    local $@ = q{};
    $failed = !eval {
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

1;

=encoding utf8

=head1 NAME

Sentry::Try - Internal: catches exceptions without touching $@

=head1 SYNOPSIS

  use Sentry::Try qw(try_catch);

  my $value = try_catch(sub { risky() }, sub ($error) { fallback($error) });

=head1 DESCRIPTION

Internal.

=head2 try_catch

Calls the first code ref in the caller's context and returns its result.
If it dies, returns what the second one returns for the error instead. The
caller's C<$@> stays as it was.

=cut
