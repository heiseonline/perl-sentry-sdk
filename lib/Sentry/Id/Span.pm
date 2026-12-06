package Sentry::Id::Span;
use Sentry::Base 'Sentry::Id';

use constant { BYTES => 8, KIND => 'span_id' };

1;

=encoding utf8

=head1 NAME

Sentry::Id::Span - Internal: span id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A span
id of 8 random bytes, see L<Sentry::Id>.

=cut
