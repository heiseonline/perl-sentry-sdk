package Sentry::Tracing::TraceId;
use Sentry::Base 'Sentry::Tracing::Id';

# 16 random bytes
use constant _HEX_LENGTH => 32;

1;

=encoding utf8

=head1 NAME

Sentry::Tracing::TraceId - Trace id (internal)

=head1 DESCRIPTION

A trace id of 16 random bytes, see L<Sentry::Tracing::Id>.

=cut
