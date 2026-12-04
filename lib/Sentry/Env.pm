package Sentry::Env;
use Sentry::Base;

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

1;

=encoding utf8

=head1 NAME

Sentry::Env - The SDK's environment variables, also in FastCGI requests

=head1 DESCRIPTION

Internal to the SDK. Reads the variables the SDK is configured with
(C<SENTRY_*>, proxies) from C<%ENV>; those missing there, e.g. because a
FastCGI request has replaced C<%ENV>, from the environment of the process
when the SDK was loaded. Deleting a variable from C<%ENV> therefore does
not unset it; setting it empty does.

=head1 FUNCTIONS

=head2 get

  my $dsn = Sentry::Env::get('SENTRY_DSN');

The value of the variable, C<undef> if it is unset or empty.

=cut
