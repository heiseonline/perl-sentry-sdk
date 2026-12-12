package Sentry::Internal::CallContext;
use Sentry::Internal::Base;

use Sentry::DataScrubber                 ();
use Sentry::Internal::CallContext::Epoch ();
use Sentry::Internal::Client::Cores      ();
use Sentry::Scope                        ();

# What a call of the SDK on behalf of the application works with (a call
# an integration wrapped, a phase of a request): resolved once where the
# call enters the SDK and passed inward. Only what derives from the client.
# The scopes stay live (Sentry::Scope::Context): the code the call wraps
# may switch them (an FCGI accept, a Coro swap, use_scopes). Immutable,
# made per call: a bless costs less than the lookups it saves.

sub current ($class) {
  my $client = Sentry::Scope->get_client;
  my $core   = Sentry::Internal::Client::Cores->of($client);
  return bless {
    client  => $client,
    core    => $core,
    options => $core->get_options,
    epoch   => Sentry::Internal::CallContext::Epoch::current(),
  }, $class;
}

sub client ($self) { $self->{client} }

# The client's Sentry::Internal::Client::Core: what the SDK's own code
# calls besides the public methods
sub core ($self) { $self->{core} }

# The client's Sentry::Options
sub options ($self) { $self->{options} }

# This context, or the one in effect if init or set_client may have
# changed the client since it was resolved: for what spans phases, e.g. a
# request whose application calls init (CGI::Application's plugin does in
# the first request)
sub fresh ($self) {
  return $self
    if $self->{epoch} == Sentry::Internal::CallContext::Epoch::current();
  return (ref $self)->current;
}

# What scrubs the data integrations collect: by the options, with the
# session cookie of the request in the isolation scope in effect now (the
# call may have switched it) and @sensitive_names
sub scrubber ($self, @sensitive_names) {
  return Sentry::DataScrubber->of_options($self->{options},
    Sentry::Scope->get_isolation_scope->session_cookie,
    @sensitive_names);
}

# The client's instance of the integration class, undef if it uses none
sub integration ($self, $class) {
  return $self->{core}->get_integration($class);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::CallContext - Internal: what one call of the SDK works with

=head1 SYNOPSIS

  my $context = Sentry::Internal::CallContext->current;
  my $pii     = $context->options->send_default_pii;
  $context->core->record_lost_event($reason, $category);
  my $data    = $context->scrubber->event_data($collected);

  # A request ending in a later phase
  $context = $context->fresh;

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Resolved
once per call where it enters the SDK (see
L<Sentry::Integration::Base/"patch">) and passed inward, instead of each
part asking the scopes for the client. C<fresh> resolves it again if
C<Sentry::SDK-E<gt>init> or a scope's C<set_client> came in between (see
C<Sentry::Internal::CallContext::Epoch>).

=cut
