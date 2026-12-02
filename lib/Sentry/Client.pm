package Sentry::Client;
use Mojo::Base -base, -signatures;

use Data::Dumper;
use Mojo::Exception;
use Mojo::Home;
use Mojo::Util 'dumper';
use POSIX ();
use List::Util 'any';
use Scalar::Util 'blessed';
use Sentry::DSN;
use Sentry::Hub::Scope;
use Sentry::Integration;
use Sentry::Logger 'logger';
use Sentry::Normalizer;
use Sentry::Options;
use Sentry::SourceFileRegistry;
use Sentry::Stacktrace;
use Sentry::Stacktrace::Registry;
use Sentry::Transport::Http;
use Sentry::Util qw(uuid4 truncate);
use Time::HiRes;
use Try::Tiny;

has _dsn     => sub ($self) { Sentry::DSN->parse($self->_options->{dsn}) };
has _options => sub { {} };
has _transport =>
  sub ($self) { Sentry::Transport::Http->new(dsn => $self->_dsn) };
has scope        => sub { Sentry::Hub::Scope->new };
has integrations => sub ($self) {
  Sentry::Integration->resolve(
    $self->_options->{integrations} // [],
    $self->_options->{default_integrations} // 1
  );
};

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);
  $self->_options(Sentry::Options->normalize($self->_options));
  return $self;
}

sub setup_integrations ($self) {
  Sentry::Integration->setup($self->integrations);
}

has _integrations_by_class =>
  sub ($self) { +{ map { (ref $_ => $_) } $self->integrations->@* } };

# The instance of the given integration class this client uses, if any.
# Called on every instrumented call.
sub get_integration ($self, $class) {
  return $self->_integrations_by_class->{$class};
}

#  (alternatively normal constructor) This takes typically an object with options + dsn.
sub from_config ($package, $config) { }

sub event_from_message (
  $self, $message,
  $level = Sentry::Severity->Info,
  $hint = undef
) {
  my %event = (
    event_id => $hint && $hint->{event_id},
    level    => $level,
    message  => $message,
  );

  return \%event;
}

sub capture_message (
  $self, $message,
  $level = undef,
  $hint  = undef,
  $scope = undef
) {
  my $event = $self->event_from_message($message, $level, $hint);

  return $self->_capture_event($event, $hint, $scope);
}

sub capture_event ($self, $event, $hint = undef, $scope = undef) {
  my $event_id = ($hint // {})->{event_id};

  return $self->_capture_event($event, $hint, $scope);
}

sub event_from_exception ($self, $exception, $hint = undef, $scope = undef) {
  # Plain strings and unblessed refs (`die { code => 42 }`) have neither a
  # stack trace nor methods to call
  my $type = ref $exception;
  if (!blessed $exception) {
    my $message = $type ? _dump_reference($exception) : $exception;
    my $frames  = Sentry::Stacktrace::Registry->frames_for($message);

    # Without a recorded stack the best we have is the capturing call site
    $exception
      = $frames
      ? Mojo::Exception->new($message)->frames($frames)
      : Mojo::Exception->new($message)->trace;
    $type ||= ref $exception;
  }

  my $stacktrace = Sentry::Stacktrace->new({
    exception    => $exception,
    frame_filter => sub ($frame) {
      $frame->module !~ m{^(Sentry::.*|Class::MOP|CGI::Carp|Try::Tiny)$};
    },
  });

  return {
    event_id  => $hint && $hint->{event_id},
    level     => ($hint && $hint->{level}) || Sentry::Severity->Error,
    exception => {
      values => [{
        type  => $type,
        value => $exception->can('to_string')
        ? $exception->to_string
        : "$exception",
        module     => $type,
        stacktrace => $stacktrace,
      }]
    }
  };
}

# Deeply nested structures (e.g. a whole request object) would bloat the event
sub _dump_reference ($reference) {
  return Data::Dumper->new([$reference])
    ->Indent(1)
    ->Sortkeys(1)
    ->Terse(1)
    ->Useqq(1)
    ->Maxdepth(3)
    ->Dump;
}

sub capture_exception ($self, $exception, $hint = undef, $scope = undef) {
  $hint = { original_exception => $exception, ($hint // {})->%* };
  my $event = $self->event_from_exception($exception, $hint);

  return $self->_capture_event($event, $hint, $scope);
}

# Returns the event id, or undef if the event was not sent
sub _capture_event ($self, $event, $hint = undef, $scope = undef) {
  return try {
    $self->_process_event($event, $hint // {}, $scope);
  } catch {
    logger->error("Capturing the event failed: $_");
    undef;
  };
}

# Captures the event by merging it with other data with defaults from the
# client. In addition, if a scope is passed to this system, the data from the
# scope passes it to the internal transport.
# sub capture_event ($self, $event, $scope) { }

# Flushes out the queue for up to timeout seconds. If the client can guarantee
# delivery of events only up to the current point in time this is preferred.
# This might block for timeout seconds. The client should be disabled or
# disposed after close is called
sub close ($self, $timeout) { }

# Same as close difference is that the client is NOT disposed after calling flush
sub flush ($self, $timeout) { }

# The parts of the event filled with arbitrary data by the application or
# integrations must not break serialization or bloat the event
sub _normalize_event ($self, $event) {
  my $options    = $self->_options;
  my $normalizer = Sentry::Normalizer->new(
    depth       => $options->{normalize_depth},
    max_breadth => $options->{normalize_max_breadth},
  );
  my %normalized = $event->%*;

  for my $key (qw(contexts extra request user)) {
    $normalized{$key} = $normalizer->normalize($normalized{$key})
      if defined $normalized{$key};
  }

  $normalized{breadcrumbs} = [
    map {
      ref $_ eq 'HASH' && defined $_->{data}
        ? { $_->%*, data => $normalizer->normalize($_->{data}) }
        : $_
    } $normalized{breadcrumbs}->@*
  ]
    if ref $normalized{breadcrumbs} eq 'ARRAY';

  return \%normalized;
}

sub _apply_client_options ($self, $event) {
  my $options          = $self->_options;
  my $max_value_length = $options->{max_value_length};

  $event->{environment} //= $options->{environment} // 'production';
  $event->{dist}        //= $options->{dist};
  $event->{release}     //= $options->{release} if $options->{release};
  $event->{server_name} //= $options->{server_name};
  $event->{contexts} = { _default_contexts(), ($event->{contexts} // {})->%* };

  $event->{message} = truncate($event->{message}, $max_value_length)
    if $event->{message};

  # Copies: the exception may come from the caller of capture_event
  if (_first_exception($event)) {
    $event->{exception} = {
      $event->{exception}->%*,
      values => [
        map {
          defined $_->{value}
            ? +{ $_->%*, value => truncate($_->{value}, $max_value_length) }
            : $_
        }
          $event->{exception}{values}->@*
      ],
    };
  }

  return;
}

sub _default_contexts () {
  state $os = do {
    my ($name, undef, $version) = eval { POSIX::uname() };
    +{ name => $name // $^O, version => $version };
  };

  # Copies: before_send may change them
  return (
    runtime => { name => 'perl', version => sprintf('%vd', $^V) },
    os      => {%$os},
  );
}

sub get_options ($self) {
  return $self->_options;
}

sub _apply_integrations_metadata ($self, $event) {
  $event->{sdk} //= {};

  my @integrations = $self->integrations->@*;
  $event->{sdk}->{integrations} = [map { ref($_) } @integrations]
    if @integrations;
}

# Adds common information to events.
#
# The information includes release and environment from `options`,
# breadcrumbs and context (extra, tags and user) from the scope.
#
# Information that is already present in the event is never overwritten. For
# nested objects, such as the context, keys are merged.
#
# @param event The original event.
# @param hint May contain additional information about the original exception.
# @param scope A scope containing event metadata.
# @returns A new event with more information.
sub _prepare_event ($self, $event, $scope, $hint = undef) {
  my %prepared = (
    $event->%*,
    sdk       => $self->_options->{_metadata}{sdk},
    platform  => 'perl',
    event_id  => $event->{event_id}  // ($hint // {})->{event_id} // uuid4(),
    timestamp => $event->{timestamp} // time,
  );

  $self->_apply_client_options(\%prepared);
  $self->_apply_integrations_metadata(\%prepared);

  # If we have scope given to us, use it as the base for further modifications.
  # This allows us to prevent unnecessary copying of data if `capture_context`
  # is not provided.
  my $final_scope = $scope;
  if (($hint // {})->{capture_context}) {
    $final_scope = ($scope // Sentry::Hub::Scope->new)->clone()
      ->update($hint->{capture_context});
  }

  # Event processors of the scope get the finished event, so this comes last
  my $result = \%prepared;
  $result = $final_scope->apply_to_event(\%prepared, $hint) if $final_scope;

  return $result && $self->_normalize_event($result);
}

sub _process_event ($self, $event, $hint, $scope) {
  my $options        = $self->_options;
  my $is_transaction = ($event->{type} // '') eq 'transaction';

  if ($is_transaction) {
    return _discard('ignore_transactions')
      if $self->_is_ignored_transaction($event);
  } else {
    return _discard('sample_rate') if rand() >= $options->{sample_rate};
    return _discard('ignore_errors') if $self->_is_ignored_error($event, $hint);
  }

  my $prepared = $self->_prepare_event($event, $scope, $hint)
    // return _discard('an event processor');

  my $callback_name
    = $is_transaction ? 'before_send_transaction' : 'before_send';
  if (my $callback = $options->{$callback_name}) {
    $prepared = $callback->($prepared, $hint) // return _discard($callback_name);
  }

  $self->_send_event($prepared);

  return $prepared->{event_id};
}

# Dropping events on purpose is no error
sub _discard ($reason) {
  logger->log("Event discarded by $reason");
  return undef;
}

sub _is_ignored_error ($self, $event, $hint) {
  my $exception = _first_exception($event) or return 0;
  my $original  = $hint->{original_exception};

  return any {
    ref $_ eq 'Regexp' ? ($exception->{value} // '') =~ $_
      : blessed $original ? $original->isa($_)
      :                     ($exception->{type} // '') eq $_;
  }
  $self->_options->{ignore_errors}->@*;
}

sub _first_exception ($event) {
  my $exception = $event->{exception};
  return ref $exception eq 'HASH' && ($exception->{values} // [])->[0];
}

sub _is_ignored_transaction ($self, $event) {
  my $name = $event->{transaction} // return 0;
  return any { $name =~ $_ } $self->_options->{ignore_transactions}->@*;
}

sub _send_event ($self, $event) {
  $self->_transport->send($event);
  return;
}

1;

