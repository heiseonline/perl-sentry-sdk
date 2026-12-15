package Sentry::SDK::Version;
use strict;
use warnings;

# Loads nothing: the sender process and tools read the version without the
# SDK. The release bumps it with Sentry::SDK's; t/sdk-version.t checks that
# both agree.
our $VERSION = '2.2.1';

1;

=encoding utf8

=head1 NAME

Sentry::SDK::Version - The version of the SDK, without loading it

=head1 SYNOPSIS

  use Sentry::SDK::Version ();
  print $Sentry::SDK::Version::VERSION;

=head1 DESCRIPTION

Holds the version of L<Sentry::SDK> and loads no other module: for tools
and processes that need the version but not the SDK.

=cut
