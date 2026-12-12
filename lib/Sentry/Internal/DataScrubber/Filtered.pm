package Sentry::Internal::DataScrubber::Filtered;
use Sentry::Internal::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(FILTERED);

# What replaces a credential. A module of its own: the sender process
# filters its log messages, too, without loading the scrubbers.
use constant FILTERED => '[Filtered]';

1;

=encoding utf8

=head1 NAME

Sentry::Internal::DataScrubber::Filtered - Internal: what replaces a
credential

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head2 FILTERED

C<[Filtered]>, what replaces a credential. Without dependencies, for the
sender process as well.

=cut
