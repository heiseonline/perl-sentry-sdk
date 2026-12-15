package Sentry::Internal::CallContext;
use Sentry::Internal::Base;

use Hash::Util::FieldHash ();
use Scalar::Util qw(weaken);
use Sentry::Client::NoOp ();
use Sentry::DataScrubber ();
use Sentry::Internal::CallContext::Epoch ();
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Process ();
use Sentry::Scope ();

# What a call of the SDK on behalf of the application works with (a call
# an integration wrapped, a phase of a request): looked up once where the
# call enters the SDK and passed inward. Only what derives from the client.
# The scopes stay live (Sentry::Scope::Context): the code the call wraps
# may switch them (an FCGI accept, a Coro swap, use_scopes).
#
# One per client, made once: what derives from a client never changes,
# and instrumented calls are hot. It holds its client weakly, the
# client's entry holds it: work a call carries on (e.g. a response
# arriving later) keeps its context, which records nothing once its
# client is gone.
Hash::Util::FieldHash::fieldhash my %Of_client;

# The context last looked up, with the scopes in effect then (held weakly)
# and the epoch: the client in effect changes only with either, and every
# instrumented call would walk the scopes for it
my ($Last, $Last_scopes, $Last_epoch);
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__,
  sub { ($Last, $Last_scopes, $Last_epoch) = () },
);

sub current($class) {
  my $scopes = Sentry::Scope::Context->active;
  my $epoch = Sentry::Internal::CallContext::Epoch::current();
  return $Last
    if $Last_scopes &&
      $scopes &&
      $scopes == $Last_scopes &&
      $epoch == $Last_epoch;

  my $client = Sentry::Scope->get_client;
  $Last = $Of_client{$client} //= $class->_of($client);
  ($Last_scopes, $Last_epoch) = ($scopes, $epoch);
  weaken $Last_scopes if $scopes;
  return $Last;
}

# That of a call whose client is gone: it records nothing
sub of_no_client($class) {
  state $no_client = Sentry::Client::NoOp->new;
  return $Of_client{$no_client} //= $class->_of($no_client);
}

sub _of($class, $client) {
  my $core = Sentry::Internal::Client::Cores->of($client);
  my $self = bless {
    client => $client,
    core => $core,
    options => $core->get_options,
    instrumentations => do {
      Hash::Util::FieldHash::fieldhash my %bound;
      \%bound;
    },
  }, $class;
  weaken $self->{$_} for qw(client core);
  return $self;
}

sub client($self) {
  return $self->{client} // (ref $self)->of_no_client->client;
}

# The client's Sentry::Internal::Client::Core: what the SDK's own code
# calls besides the public methods
sub core($self) {
  return $self->{core} // Sentry::Internal::Client::Cores->of($self->client);
}

# The client's Sentry::Options
sub options($self) {
  $self->{options};
}

# The instrumentation $configured (an integration's) bound to this context,
# made once per client, not per call
sub instrumentation($self, $configured) {
  return $self->{instrumentations}{$configured} //= $configured->for_call(
    $self,
  );
}

# What scrubs the data integrations collect: by the options, with the
# session cookie of the request in the isolation scope in effect now (the
# call may have switched it) and @sensitive_names
sub scrubber($self, @sensitive_names) {
  return Sentry::DataScrubber->of_options(
    $self->{options},
    Sentry::Scope->get_isolation_scope->session_cookie,
    @sensitive_names,
  );
}

# The client's instance of the integration class, undef if it uses none
# or is gone. Asked on every instrumented call; the client's integrations
# never change.
sub integration($self, $class) {
  return undef if !$self->{core};
  return ($self->{integrations} //= $self->{core}->integrations)->get($class);
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::CallContext - Internal: what one call of the SDK works with

=head1 SYNOPSIS

  my $context = Sentry::Internal::CallContext->current;
  my $pii = $context->options->send_default_pii;
  $context->core->record_lost_event($reason, $category);
  my $data = $context->scrubber->event_data($collected);


=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. One per
client, made once: a call entering the SDK (see
L<Sentry::Integration::Base/"patch">) looks up that of the client in
effect and passes it inward, instead of each part asking the scopes for
the client. What spans phases (a request) looks it up again if
C<Sentry::SDK-E<gt>init> or a scope's C<set_client> came in between (see
C<Sentry::Internal::CallContext::Epoch>).

=cut
