package Sentry::Internal::SdkIo;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(as_sdk_io is_sdk_io);

# Dynamically scoped, so that it covers what the delivery calls
## no critic (Variables::ProhibitPackageVars)
our $Sdk_io = 0;
## use critic

# HTTP::Tiny catches its failures with eval: the application's $@ (e.g.
# while it flushes in its error handling) stays as it was
sub as_sdk_io ($cb) {
  local $Sdk_io = 1;    ## no critic (Variables::ProhibitLocalVars)
  local $@      = $@;
  return $cb->();
}

sub is_sdk_io () {
  return $Sdk_io;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::SdkIo - Internal: the SDK's own requests to Sentry

=head1 SYNOPSIS

  my $response = as_sdk_io(sub { $http->post($url, $request) });

  # in an integration
  return $orig->(@args) if is_sdk_io();

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. While the
SDK sends to Sentry, integrations recording HTTP requests and processes
leave that I/O alone.

=head1 FUNCTIONS

=head2 as_sdk_io

Runs code as the SDK's own I/O and returns what it returns. The caller's
C<$@> stays as it was.

=head2 is_sdk_io

Whether the code runs as the SDK's own I/O.

=cut
