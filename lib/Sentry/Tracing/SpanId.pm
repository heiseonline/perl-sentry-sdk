package Sentry::Tracing::SpanId;
use Sentry::Base 'Sentry::Tracing::Id';

# 8 random bytes
use constant _HEX_LENGTH => 16;
use constant _KIND       => 'span_id';

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::SpanId - Internal: span id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A span id of 8 random bytes, see L<Sentry::Tracing::Id>.

=cut
