package Sentry::Id::Session;
use Sentry::Base 'Sentry::Id::Uuid';

use constant KIND => 'session';

1;

=encoding utf8

=head1 NAME

Sentry::Id::Session - Internal: session id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The id
of a session, a UUID, see L<Sentry::Id::Uuid>.

=cut
