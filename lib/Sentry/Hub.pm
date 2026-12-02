package Sentry::Hub;
use Mojo::Base -base, -signatures;

use List::Util qw(any);
use Mojo::URL;
use Sentry::Hub::Scope;
use Sentry::Integration::Patcher ();
use Sentry::Logger               qw(logger);
use Sentry::Severity;
use Sentry::Tracing::SamplingMethod;
use Sentry::Tracing::Transaction;
use Sentry::Util qw(random);
use Time::HiRes  qw(time);
use Try::Tiny    qw(catch finally try);

use constant _HTTP_PORT  => 80;
use constant _HTTPS_PORT => 443;

my $Instance;

has _last_event_id => undef;
has client         => undef;
has scopes         => sub { [Sentry::Hub::Scope->new] };

sub reset ($self) {
  $self->scopes([Sentry::Hub::Scope->new]);
}

sub bind_client ($self, $client) {
  $self->client($client);
  $client->setup_integrations() if $client;
}

# Callable on the class (the current hub) and on a hub instance
sub get_current_scope ($self) {
  my $hub = ref $self ? $self : $self->get_current_hub;
  return $hub->scopes->[-1];
}

sub get_current_hub {
  $Instance //= Sentry::Hub->new();
  return $Instance;
}

sub configure_scope ($self, $cb) {
  $cb->($self->get_current_scope);
}

sub push_scope ($self) {
  my $scope = $self->get_current_scope->clone;
  push $self->scopes->@*, $scope;
  return $scope;
}
sub pop_scope ($self) { pop @{ $self->scopes } }

sub with_scope ($self, $cb) {
  return $self->run_in_scope($self->get_current_scope->clone, $cb);
}

# For callbacks that run after the scope they belong to has been popped, e.g.
# when a delayed response is rendered
sub run_in_scope ($self, $scope, $cb) {
  push $self->scopes->@*, $scope;

  # Without a catch block Try::Tiny would swallow the exception
  return try {
    $cb->($scope);
  } catch {
    die $_;
  } finally {
    $self->pop_scope;
  };
}

# Returns what the client returns, i.e. the event id unless the event was
# dropped
sub _invoke_client ($self, $method, @args) {
  my $client = $self->client or return undef;
  my $scope  = $self->get_current_scope;

  # Capturing must never break the application
  return try {
    $client->$method(@args, $scope);
  } catch {
    logger->error("Calling $method on the client failed: $_");
    undef;
  };
}

sub last_event_id ($self) {
  return $self->_last_event_id;
}

sub _remember_event_id ($self, $event_id) {
  $self->_last_event_id($event_id) if defined $event_id;
  return $event_id;
}

sub capture_message ($self, $message, $level = undef, $hint = undef) {
  return $self->_remember_event_id($self->_invoke_client(
    'capture_message', $message, $level // Sentry::Severity->Info, $hint
  ));
}

sub capture_exception ($self, $exception, $hint = undef) {
  return $self->_remember_event_id(
    $self->_invoke_client('capture_exception', $exception, $hint));
}

# Transactions are no events the user could refer to, e.g. in a feedback form
sub capture_event ($self, $event, $hint = undef) {
  my $event_id = $self->_invoke_client('capture_event', $event, $hint);
  return ($event->{type} // '') eq 'transaction'
    ? $event_id
    : $self->_remember_event_id($event_id);
}

sub add_breadcrumb ($self, $crumb, $hint = undef) {
  $self->get_current_scope->add_breadcrumb($crumb, $hint);
}

sub sample ($self, $transaction, $sampling_context) {
  my $client  = $self->client;
  my $options = ($client && $client->get_options) // {};

  #  nothing to do if there's no client or if tracing is disabled
  if (!$client || !$options->{traces_sample_rate}) {
    $transaction->sampled(0);
    return $transaction;
  }

  # if the user has forced a sampling decision by passing a `sampled` value in
  # their transaction context, go with that
  if (defined $transaction->sampled) {
    $transaction->sampling_method(Sentry::Tracing::SamplingMethod->Explicit);
    $transaction->sample_rate($transaction->sampled ? 1 : 0);
    return $transaction;
  }

  my $sample_rate;

  if (defined $sampling_context->{parent_sampled}) {
    $sample_rate = $sampling_context->{parent_sampled} ? 1 : 0;
    $transaction->sampling_method(Sentry::Tracing::SamplingMethod->Inheritance);
  } else {
    $sample_rate = $options->{traces_sample_rate};
    $transaction->sampling_method(Sentry::Tracing::SamplingMethod->Rate);
  }
  $transaction->sample_rate($sample_rate);

  if (!$sample_rate) {
    logger->log(
      'Discarding transaction because a negative sampling decision was inherited or traces_sample_rate is 0',
      'Tracing'
    );
    $transaction->sampled(0);
    return $transaction;
  }

  # random() is in [0, 1), so a rate of 1 keeps every transaction
  $transaction->sampled(random() < $sample_rate);

  # if we're not going to keep it, we're done
  if (!$transaction->sampled) {
    logger->log(
      "Discarding transaction because it's not included in the random sample (sampling rate = $sample_rate)",
      'Tracing',
    );
    return $transaction;
  }

  logger->log(
    sprintf(
      'Starting %s transaction - %s',
      $transaction->op // '(unknown op)',
      $transaction->name
    ),
    'Tracing',
  );
  return $transaction;
}

# Without a client nobody traces, so there is nothing to propagate. A string
# is a host or a URL prefix: as substring, "api.example.com" would also match
# "https://evil.example/?api.example.com" and hand out the trace.
sub should_propagate_trace ($self, $url) {
  my $client  = $self->client or return 0;
  my $targets = $client->get_options->{trace_propagation_targets};

  return 1 unless $targets;

  my $parsed = Mojo::URL->new($url);
  return
    any { ref $_ eq 'Regexp' ? $url =~ $_ : _matches_target($parsed, $_) }
    $targets->@*;
}

# A prefix is compared by parts: as text, "https://api.example.com" would
# also be a prefix of "https://api.example.com.evil.example/" and of
# "https://api.example.com@evil.example/"
sub _matches_target ($url, $target) {
  my $host = lc($url->host // '');
  return lc $target eq $host if $target !~ m{://};

  my $prefix = Mojo::URL->new($target);
  return 0
    if $url->protocol ne $prefix->protocol
    || $host ne lc($prefix->host // '')
    || _port($url) ne _port($prefix);

  my $path = $prefix->path->to_string;
  return 1 if $path eq '' || $path eq '/';

  my $url_path = $url->path->to_string;
  return 0 if index($url_path, $path) != 0;
  return
       $path =~ m{/\z}
    || length $url_path == length $path
    || substr($url_path, length $path, 1) eq '/';
}

sub _port ($url) {
  return $url->port // ($url->protocol eq 'https' ? _HTTPS_PORT : _HTTP_PORT);
}

sub start_transaction ($self, $context, $custom_sampling_context = {}) {
  Sentry::Integration::Patcher::run_pending();

  my $client      = $self->client;
  my $transaction = Sentry::Tracing::Transaction->new({
    $context->%*,
    _hub            => $self,
    start_timestamp => time,
    ($client ? (max_spans => $client->get_options->{max_spans}) : ()),
  });

  return $self->sample(
    $transaction,
    {
      parent_sampled => $context->{parent_sampled},
      ($custom_sampling_context // {})->%*,
    }
  );
}

1;

__END__

=encoding utf-8

=head1 NAME

Sentry::Hub - Holds the client and the stack of scopes

=head1 METHODS

=head2 get_current_hub

  my $hub = Sentry::Hub->get_current_hub;

Returns the process-wide hub.

=head2 get_current_scope

  my $scope = Sentry::Hub->get_current_scope;
  my $scope = $hub->get_current_scope;

Returns the scope on top of the stack.

=head2 with_scope

  $hub->with_scope(sub ($scope) { ... });

Runs the callback with a copy of the current scope as current scope.
Exceptions of the callback are rethrown after the scope has been removed
again; the callback's result is returned.

=head2 run_in_scope

  $hub->run_in_scope($scope, sub ($scope) { ... });

Like L</with_scope>, but with the given scope. Use it in callbacks of
non-blocking operations, which run after the scope they belong to has been
left.

=cut
