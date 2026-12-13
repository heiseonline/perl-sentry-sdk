package Sentry::Internal::Client::NoOp;
use Sentry::Internal::Base -base;

use Sentry::Options ();

# What the NoOp client (Sentry::Client::NoOp) and the NoOp core
# (Sentry::Internal::Client::Core::NoOp) both do for the public methods of
# a client: nothing. Neither is the other.

sub is_active($self) {
  false;
}

# The defaults: a disabled SDK records nothing the options would limit
sub get_options($self) {
  state $options = Sentry::Options->new;
  return $options;
}

sub get_integration($self, $class) {
  undef;
}

sub capture_message($self, @) {
  undef;
}

sub capture_exception($self, @) {
  undef;
}

sub capture_event($self, @) {
  undef;
}

sub capture_feedback($self, @) {
  undef;
}

sub capture_log($self, @) {
  return;
}

sub capture_metric($self, @) {
  return;
}

sub capture_span($self, @) {
  return;
}

sub capture_check_in($self, @) {
  undef;
}

sub capture_session($self, @) {
  return;
}

sub flush($self, $timeout = undef) {
  true;
}

sub close($self, $timeout = undef) {
  true;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::NoOp - Internal: the public methods of a client, doing nothing

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
base of L<Sentry::Client::NoOp> and C<Sentry::Internal::Client::Core::NoOp>.

=cut
