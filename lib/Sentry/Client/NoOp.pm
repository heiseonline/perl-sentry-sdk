package Sentry::Client::NoOp;
use Sentry::Internal::Base -base;

use Sentry::Options ();

# The client before init and without DSN. Code asking for the client never
# has to check for undef, and nothing is recorded or sent.

sub integrations ($self) {
  require Sentry::Internal::Client::Integrations;
  return Sentry::Internal::Client::Integrations->new;
}

sub is_active ($self) { !!0 }

# The defaults: a disabled SDK records nothing the options would limit
sub get_options ($self) {
  state $options = Sentry::Options->new;
  return $options;
}

sub get_integration ($self, $class) {undef}

sub local_variables ($self) {undef}

sub setup_integrations ($self) {return}

sub should_propagate_trace ($self, $url) {0}

sub is_sentry_url ($self, $url) { !!0 }

sub org_id ($self) {undef}

sub is_tracing_enabled ($self) { !!0 }

sub downsample_factor ($self) {0}

sub before_start_root_span ($self) {return}

sub dynamic_sampling_context ($self, %trace) {
  return { map { defined $trace{$_} ? ($_ => "$trace{$_}") : () } keys %trace };
}

sub capture_message ($self, @) {undef}

sub capture_exception ($self, @) {undef}

sub capture_event ($self, @) {undef}

sub capture_feedback ($self, @) {undef}

sub capture_log ($self, @) {return}

sub capture_metric ($self, @) {return}

sub capture_span ($self, @) {return}

sub drop_buffered_spans_of ($self, @) {return}

sub send_buffered ($self, @) {return}

sub send_due ($self, @) { !!0 }

sub disconnect ($self) {return}

sub record_lost_event ($self, @) {return}

sub start_session ($self, @) {undef}

sub continue_application_session ($self, @) {undef}

sub end_session ($self, @) {return}

sub end_application_session ($self, @) {return}

sub capture_session ($self, @) {return}

sub capture_check_in ($self, @) {undef}

sub flush ($self, $timeout = undef) {1}

sub close ($self, $timeout = undef) {1}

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
