package Sentry::Tracing::SpanId;
use Sentry::Base 'Sentry::Tracing::Id';

# 8 random bytes
use constant _HEX_LENGTH => 16;

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::SpanId - Span id (internal)

=head1 DESCRIPTION

A span id of 8 random bytes, see L<Sentry::Tracing::Id>.

=cut
