package Sentry::Client::NoOp;
use Sentry::Internal::Base -base;

use Sentry::Internal::Client::Core::NoOp ();

# The client before init and without DSN. Code asking for the client never
# has to check for undef, and nothing is recorded or sent. Its core is
# Sentry::Internal::Client::Core::NoOp.

sub is_active ($self) { !!0 }

# Those of its core: the defaults
sub get_options ($self) {
  return Sentry::Internal::Client::Core::NoOp->get_options;
}

sub get_integration ($self, $class) {undef}

sub capture_message ($self, @) {undef}

sub capture_exception ($self, @) {undef}

sub capture_event ($self, @) {undef}

sub capture_feedback ($self, @) {undef}

sub capture_log ($self, @) {return}

sub capture_metric ($self, @) {return}

sub capture_span ($self, @) {return}

sub capture_check_in ($self, @) {undef}

sub capture_session ($self, @) {return}

sub flush ($self, $timeout = undef) { !!1 }

sub close ($self, $timeout = undef) { !!1 }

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
