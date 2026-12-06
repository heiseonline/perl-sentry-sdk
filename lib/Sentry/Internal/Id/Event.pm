package Sentry::Internal::Id::Event;
use Sentry::Internal::Base 'Sentry::Internal::Id::Uuid';

use constant KIND => 'event';

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Id::Event - Internal: event id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The id
of an event, a UUID, see L<Sentry::Internal::Id::Uuid>.

=cut
