package Sentry::Internal::Client::Core::NoOp;
use Sentry::Internal::Base -base;

use Sentry::Options ();

# The core of a client before init and without DSN (Sentry::Client::NoOp):
# code asking for a core never has to check for undef, and nothing is
# recorded or sent. Holds nothing: one for all, see
# Sentry::Internal::Client::Cores.

# Shared by all clients without a core of their own: none of them
sub client ($self) {undef}

sub is_active ($self) { !!0 }

# The defaults: a disabled SDK records nothing the options would limit
sub get_options ($self) {
  state $options = Sentry::Options->new;
  return $options;
}

sub get_integration ($self, $class) {undef}

sub transport ($self) {undef}

sub integrations ($self) {
  require Sentry::Internal::Client::Integrations;
  return Sentry::Internal::Client::Integrations->new;
}

sub buffers ($self) {undef}

sub setup_integrations ($self) {return}

sub local_variables ($self) {undef}

sub current_stacktrace ($self) {undef}

sub stacktrace_options ($self) { () }

sub should_propagate_trace ($self, $url) { !!0 }

sub is_sentry_url ($self, $url) { !!0 }

sub org_id ($self) {undef}

sub is_tracing_enabled ($self) { !!0 }

sub downsample_factor ($self) {0}

sub before_start_root_span ($self) {return}

sub dynamic_sampling_context ($self, %trace) {
  return { map { defined $trace{$_} ? ($_ => "$trace{$_}") : () } keys %trace };
}

sub event_from_message ($self, @) { {} }

sub event_from_exception ($self, @) { {} }

sub capture_message ($self, @) {undef}

sub capture_exception ($self, @) {undef}

sub capture_event ($self, @) {undef}

sub capture_feedback ($self, @) {undef}

sub capture_log ($self, @) {return}

sub capture_metric ($self, @) {return}

sub capture_span ($self, @) {return}

sub capture_check_in ($self, @) {undef}

sub capture_session ($self, @) {return}

sub drop_buffered_spans_of ($self, @) {return}

sub send_buffered ($self, @) {return}

sub send_due ($self, @) { !!0 }

sub disconnect ($self) {return}

sub record_lost_event ($self, @) {return}

sub start_session ($self, @) {undef}

sub continue_application_session ($self, @) {undef}

sub end_session ($self, @) {return}

sub end_application_session ($self, @) {return}

sub flush ($self, $timeout = undef) { !!1 }

sub close ($self, $timeout = undef) { !!1 }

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
