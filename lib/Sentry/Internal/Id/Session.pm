package Sentry::Internal::Id::Session;
use Sentry::Internal::Base 'Sentry::Internal::Id::Uuid';

use constant KIND => 'session';

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Id::Session - Internal: session id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The id
of a session, a UUID, see L<Sentry::Internal::Id::Uuid>.

=cut
