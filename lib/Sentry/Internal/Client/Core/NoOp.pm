package Sentry::Internal::Client::Core::NoOp;
use Sentry::Internal::Base 'Sentry::Internal::Client::NoOp';

use Sentry::Internal::Client::Hooks ();

# The core of a client before init and without DSN (Sentry::Client::NoOp):
# code asking for a core never has to check for undef, and nothing is
# recorded or sent. Holds nothing: one for all, see
# Sentry::Internal::Client::Cores. The public methods of a client are
# those of Sentry::Internal::Client::NoOp.

# Shared by all clients without a core of their own: none of them
sub client($self) {
  undef;
}

sub transport($self) {
  undef;
}

sub integrations($self) {
  require Sentry::Internal::Client::Integrations;
  return Sentry::Internal::Client::Integrations->new;
}

sub scheduler($self) {
  undef;
}

# Never emitted: the hooks of every client do not run for none
sub hooks($self) {
  state $hooks = Sentry::Internal::Client::Hooks->new;
  return $hooks;
}

sub unit_of_work_ended($self) {
  return;
}

sub due_check_interval($self, $max) {
  $max;
}

sub prepare_integrations($self) {
  return;
}

sub setup_integrations($self) {
  return;
}

sub local_variables($self) {
  undef;
}

sub current_stacktrace($self) {
  undef;
}

sub stacktrace_options($self) {
  ();
}

sub should_propagate_trace($self, $url) {
  false;
}

sub is_sentry_url($self, $url) {
  false;
}

sub org_id($self) {
  undef;
}

sub is_tracing_enabled($self) {
  false;
}

sub downsample_factor($self) {
  0;
}

sub before_start_root_span($self) {
  return;
}

sub dynamic_sampling_context($self, %trace) {
  return { map { defined $trace{$_} ? ($_ => "$trace{$_}") : () } keys %trace };
}

sub event_from_message($self, @) {
  {};
}

sub event_from_exception($self, @) {
  {};
}

sub drop_buffered_spans_of($self, @) {
  return;
}

sub send_buffered($self, @) {
  return;
}

sub send_due($self, @) {
  false;
}

sub disconnect($self) {
  return;
}

sub record_lost_event($self, @) {
  return;
}

sub start_session($self, @) {
  undef;
}

sub start_application_session($self, @) {
  return;
}

sub continue_application_session($self, @) {
  undef;
}

sub end_session($self, @) {
  return;
}

sub end_application_session($self, @) {
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::Core::NoOp - Internal: the core of a client that sends nothing

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
core of L<Sentry::Client::NoOp> and of any client without a core of its
own (see C<Sentry::Internal::Client::Cores>): it has the methods of
C<Sentry::Internal::Client::Core>, records nothing and sends nothing.

=cut
