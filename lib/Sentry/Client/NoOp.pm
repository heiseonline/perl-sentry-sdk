package Sentry::Client::NoOp;
use Sentry::Internal::Base 'Sentry::Internal::Client::NoOp';

# The client before init and without DSN. Code asking for the client never
# has to check for undef, and nothing is recorded or sent. Its core is
# Sentry::Internal::Client::Core::NoOp. The methods are those of
# Sentry::Internal::Client::NoOp.

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Client::NoOp - The client of an SDK that is not initialized

=head1 DESCRIPTION

L<Sentry::SDK/"get_client"> returns it before L<Sentry::SDK/"init"> and when
no DSN is configured. It has the interface of L<Sentry::Client>, captures
nothing and sends nothing; C<is_active> returns false.

=cut
