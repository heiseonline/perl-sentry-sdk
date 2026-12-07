package Sentry::Internal::Id::Span;
use Sentry::Internal::Base 'Sentry::Internal::Id';

use constant { BYTES => 8, KIND => 'span_id' };

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Id::Span - Internal: span id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A span
id of 8 random bytes, see L<Sentry::Internal::Id>.

=cut
