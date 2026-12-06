package Sentry::Id::Event;
use Sentry::Base 'Sentry::Id::Uuid';

use constant KIND => 'event';

1;

=encoding utf8

=head1 NAME

Sentry::Id::Event - Internal: event id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The id
of an event, a UUID, see L<Sentry::Id::Uuid>.

=cut
