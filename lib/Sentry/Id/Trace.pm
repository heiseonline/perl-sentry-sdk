package Sentry::Id::Trace;
use Sentry::Base 'Sentry::Id';

use constant { BYTES => 16, KIND => 'trace_id' };

1;

=encoding utf8

=head1 NAME

Sentry::Id::Trace - Internal: trace id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A trace
id of 16 random bytes, see L<Sentry::Id>.

=cut
