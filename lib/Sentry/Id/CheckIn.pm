package Sentry::Id::CheckIn;
use Sentry::Base 'Sentry::Id::Uuid';

use constant KIND => 'check_in';

1;

=encoding utf8

=head1 NAME

Sentry::Id::CheckIn - Internal: check-in id

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The id
of a check-in, a UUID, see L<Sentry::Id::Uuid>.

=cut
