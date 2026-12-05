package Sentry::Tracing::TraceId;
use Sentry::Base 'Sentry::Tracing::Id';

# 16 random bytes
use constant _HEX_LENGTH => 32;
use constant _KIND       => 'trace_id';

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::TraceId - Internal: trace id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A trace id of 16 random bytes, see L<Sentry::Tracing::Id>.

=cut
