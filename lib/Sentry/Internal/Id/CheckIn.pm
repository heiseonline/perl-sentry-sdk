package Sentry::Internal::Id::CheckIn;
use Sentry::Internal::Base 'Sentry::Internal::Id::Uuid';

use constant KIND => 'check_in';

# The nil UUID updates the latest check-in in progress:
# https://develop.sentry.dev/sdk/telemetry/check-ins/#updating-in_progress-check-ins
use constant _ZERO_IS_VALID => !!1;

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Id::CheckIn - Internal: check-in id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The id
of a check-in, a UUID, see L<Sentry::Internal::Id::Uuid>. The nil UUID is valid: it
updates the latest check-in in progress.

=cut
