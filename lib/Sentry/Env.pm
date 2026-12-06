package Sentry::Env;
use Sentry::Internal::Base;

use Scalar::Util qw(blessed);

# FastCGI (FCGI) replaces %ENV with the parameters of each request, which
# hold the variables of the process only if the web server passes them. The
# process's own are kept as they were when the SDK was loaded, usually
# before the first request. Loaded in a CGI request, HTTP_PROXY is the
# client's Proxy header (httpoxy).
my %Process = map { ($_ => $ENV{$_}) }
  grep { (/\ASENTRY_/ || /_proxy\z/i) && !_is_client_proxy($_) } keys %ENV;

sub _is_client_proxy ($name) {
  return $name eq 'HTTP_PROXY' && exists $ENV{REQUEST_METHOD};
}

# Only variables missing from %ENV fall back to the process: an empty one
# turns a setting off (e.g. a web server's empty SENTRY_DSN for a host).
# Deployments often define variables they don't use as empty strings: those
# count as unset.
sub get ($name) {
  my $value = exists $ENV{$name} ? $ENV{$name} : $Process{$name};
  return defined $value && length $value ? $value : undef;
}

# The words of sentry-python's env_to_bool, also for options: Perl's truth
# would turn "false" and "off" on
my %FLAGS = (
  (map { ($_ => !!1) } qw(true t yes y on 1)),
  (map { ($_ => !!0) } qw(false f no n off 0)),
);

use constant FLAG_WORDS => 'true/false, t/f, yes/no, y/n, on/off, 1/0';

# A native boolean (false is ''), a JSON boolean or a flag word as boolean;
# undef for anything else
sub flag ($value) {
  return undef if !defined $value;
  if (ref $value) {
    return blessed($value)
      && $value->isa('JSON::PP::Boolean') ? !!$value : undef;
  }
  return length $value ? $FLAGS{ lc $value } : !!0;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Env - The SDK's environment variables, also in FastCGI requests

=head1 DESCRIPTION

Reads the variables the SDK is configured with (C<SENTRY_*>, proxies)
from C<%ENV>; those missing there, e.g. because a FastCGI request has
replaced C<%ENV>, from the environment of the process when the SDK was
loaded. Deleting a variable from C<%ENV> therefore does not unset it;
setting it empty does.

Framework plugins that combine their own configuration with the SDK's
variables (say, a configuration file first, then C<SENTRY_ENVIRONMENT>)
read the variables with L</get>, so that they see the same values as the
SDK, also in FastCGI requests.

=head1 FUNCTIONS

=head2 get

  my $dsn = Sentry::Env::get('SENTRY_DSN');

The value of the variable, C<undef> if it is unset or empty.

=head2 flag

  my $enabled = Sentry::Env::flag(Sentry::Env::get('SENTRY_DEBUG'));

The value as native boolean if it is one, a L<JSON::PP::Boolean> or one of
the words C<true>, C<t>, C<yes>, C<y>, C<on>, C<1>, C<false>, C<f>, C<no>,
C<n>, C<off>, C<0> (any case); C<undef> otherwise.

=cut
