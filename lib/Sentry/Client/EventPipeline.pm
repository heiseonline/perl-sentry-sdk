package Sentry::Client::EventPipeline;
use Sentry::Base -base;

use List::Util                             qw(any);
use POSIX                                  ();
use Scalar::Util                           qw(blessed reftype);
use Sentry::Attachment                     ();
use Sentry::Client::EventPipeline::Failure ();
use Sentry::Client::Feedback               ();
use Sentry::Clock                          ();
use Sentry::DataScrubber                   ();
use Sentry::Envelope::Item                 ();
use Sentry::Exception                      ();
use Sentry::Grouping                       ();
use Sentry::Hook                           qw(returned_event);
use Sentry::Id::Event                      ();
use Sentry::Integration                    ();
use Sentry::JSON                           qw(false true);
use Sentry::Logger                         qw(logger);
use Sentry::Normalizer                     ();
use Sentry::Random                         qw(random);
use Sentry::Scope                          ();
use Sentry::Transport::ClientReports       qw(BEFORE_SEND CALLBACK_ERROR
  EVENT_PROCESSOR INTERNAL_SDK_ERROR INVALID SAMPLE_RATE);
use Sentry::Try  qw(try_catch);
use Sentry::Util qw(truncate without_empty);

# What a client does with an event, from the capture to the envelope, as
# named steps, in the order of the spec's event pipeline
# (https://develop.sentry.dev/sdk/foundations/client/#event-pipeline): the
# data of the client and the scope, the processors, ignore_errors,
# before_send, the session, sampling, and the envelope. The developer's
# filters come before the session, which counts what sampling drops.
# Each step returns the event, changed or not, or undef to drop it. A step
# that dies drops it as well: the step's name is in the log and the
# reason it gives goes into the client reports.

# The client's options (Sentry::Options), its Sentry::Client::Sender,
# Sentry::Client::ReleaseHealth and integrations
has options        => sub { die 'options is required' };
has sender         => sub { die 'sender is required' };
has release_health => sub { die 'release_health is required' };
has integrations   => sub { [] };

# Errors and messages, and feedback, which is neither filtered nor sampled
# and gets no stack trace or grouping of errors
my %STEPS_OF = (
  error => [qw(defaults attach_stacktrace serialize_stacktraces
    capture_context attachments scope error_processors event_processors
    integrations global_processors ignore_errors normalize scrub before_send
    tags grouping session sample_rate send)],
  feedback => [qw(defaults capture_context attachments scope
    event_processors integrations global_processors normalize scrub
    before_send_feedback validate tags send)],
);

# The client report reasons of the events a step drops (returns undef for)
# and of those it fails for (dies). Steps not listed here drop nothing:
# their failures are the SDK's. Ignored errors count as dropped by an event
# processor, as the spec of client reports allows.
my %REASONS = (
  ignore_errors        => { drops => EVENT_PROCESSOR },
  sample_rate          => { drops => SAMPLE_RATE },
  error_processors     => { drops => EVENT_PROCESSOR, fails => CALLBACK_ERROR },
  event_processors     => { drops => EVENT_PROCESSOR, fails => CALLBACK_ERROR },
  integrations         => { drops => EVENT_PROCESSOR, fails => CALLBACK_ERROR },
  global_processors    => { drops => EVENT_PROCESSOR, fails => CALLBACK_ERROR },
  before_send          => { drops => BEFORE_SEND,     fails => CALLBACK_ERROR },
  before_send_feedback => { drops => BEFORE_SEND,     fails => CALLBACK_ERROR },
  validate             => { drops => INVALID },
);

# Resolved when the module is loaded: a step without its method fails
# there, not with the first event
my %PIPELINES = map { ($_ => _pipeline($_)) } keys %STEPS_OF;

sub _pipeline ($type) {
  return [map { _step($_) } $STEPS_OF{$type}->@*];
}

# Called by name: a subclass or a test may replace a step
sub _step ($name) {
  my $method = "_step_$name";
  die "No method for the event step $name\n" if !__PACKAGE__->can($method);
  return {
    name   => $name,
    method => $method,
    drops  => $REASONS{$name}{drops},
    fails  => $REASONS{$name}{fails} // INTERNAL_SDK_ERROR,
  };
}

# The names of the steps events of $type (error or feedback) pass
sub steps ($class, $type) {
  return map { $_->{name} } $PIPELINES{$type}->@*;
}

# Returns the event as sent, or undef if it was dropped
sub run ($self, $event, $capture) {
  for my $step ($PIPELINES{ _type($event) }->@*) {
    my ($name, $method) = $step->@{qw(name method)};
    my $given = $event;
    my $failed;
    $event = try_catch(
      sub { returned_event($self->$method($event, $capture)) },
      sub ($error) {
        my ($culprit, $reason)
          = Sentry::Client::EventPipeline::Failure->of($error, $name);
        logger->error("$culprit failed, dropping the event: $reason");
        $failed = !!1;
        return undef;
      }
    );
    return $self->_discard($step->{fails}, $given) if $failed;
    next                                           if defined $event;

    logger->log("Event discarded by $name");
    return $self->_discard($step->{drops}, $given) if defined $step->{drops};
    logger->error("$name dropped the event, which it never should");
    return $self->_discard(INTERNAL_SDK_ERROR, $given);
  }
  return $event;
}

# Anything but feedback is an error or a message: a broken event fails in
# the first step
sub _type ($event) {
  return
    ref $event eq 'HASH'
    && ($event->{type} // '') eq 'feedback' ? 'feedback' : 'error';
}

sub _discard ($self, $reason, $event) {
  $self->sender->record_lost_item($reason,
    Sentry::Envelope::Item->for_event(ref $event eq 'HASH' ? $event : {}));
  return undef;
}

# The steps, called by name (see _step)
## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)

sub _step_ignore_errors ($self, $event, $capture) {
  return $self->_is_ignored_error($event, $capture->hint) ? undef : $event;
}

# After the session: errors dropped to save quota count for release health,
# and a crash is sent without its event (see the step session)
sub _step_sample_rate ($self, $event, $capture) {
  my $rate = $self->options->{sample_rate};
  return $event if $rate >= 1 || random() < $rate;
  my @session_update = $capture->session_update->@*;
  $self->sender->send_items(@session_update) if @session_update;
  return undef;
}

# A copy, which the following steps may change in place: the event may be
# the caller's
sub _step_defaults ($self, $event, $capture) {
  my %prepared = (
    $event->%*,
    sdk      => $self->sender->sdk,
    platform => 'perl',
    event_id => $event->{event_id} // $capture->hint->{event_id}
      // Sentry::Id::Event->generate->to_string,
    timestamp => $event->{timestamp} // Sentry::Clock::now(),
  );
  $self->_apply_options(\%prepared);
  $self->_apply_integrations_metadata(\%prepared);

  # Breadcrumbs are a list until they are sent, also those given wrapped
  my $breadcrumbs = $prepared{breadcrumbs};
  $prepared{breadcrumbs} = $breadcrumbs->{values}
    if ref $breadcrumbs eq 'HASH' && ref $breadcrumbs->{values} eq 'ARRAY';
  return \%prepared;
}

# Like sentry-python with attach_stacktrace: messages get the stack of the
# place they were captured at, as current thread. Sentry groups them by it.
sub _step_attach_stacktrace ($self, $event, $capture) {
  return $event
    if !$self->options->{attach_stacktrace}
    || any { defined $event->{$_} } qw(exception stacktrace threads);

  my $stacktrace = $capture->client->current_stacktrace;
  return $event if !$stacktrace->frames->@*;

  $event->{threads} = { values =>
      [{ stacktrace => $stacktrace, crashed => false, current => true }] };
  return $event;
}

# Event processors and hooks must see the frames as they are sent, not the
# objects of the SDK. Copies: the exception may come from the caller of
# capture_event.
sub _step_serialize_stacktraces ($self, $event, $capture) {
  for my $key (qw(exception threads)) {
    my $values = ref $event->{$key} eq 'HASH' && $event->{$key}{values};
    next if ref $values ne 'ARRAY';
    $event->{$key} = {
      $event->{$key}->%*,
      values => [map { _with_serialized_stacktrace($_) } $values->@*],
    };
  }
  return $event;
}

# The capture context (e.g. of capture_exception) applies to this event
# only: to a copy of the scope
sub _step_capture_context ($self, $event, $capture) {
  my $context = $capture->hint->{capture_context} or return $event;
  $capture->scope(
    ($capture->scope // Sentry::Scope->new)->clone->update($context));
  return $event;
}

# Those given in the hint (e.g. to capture_feedback), then the scope's,
# into the hint: like sentry-python, before_send sees them there. One with
# wrong arguments must not cost the event.
sub _step_attachments ($self, $event, $capture) {
  my ($hint, $scope) = ($capture->hint, $capture->scope);
  $hint->{attachments} = [
    grep {defined} map { _attachment($_) } ($hint->{attachments} // [])->@*,
    $scope ? $scope->attachments->@* : ()
  ];
  return $event;
}

sub _step_scope ($self, $event, $capture) {
  my $scope = $capture->scope or return $event;
  return $scope->apply_to_event($event);
}

# The processors as the spec orders them, those of the scope first, then
# the global ones: the error processors and event processors of the
# scope, the integrations (which sentry-python registers as the first
# global processors), the global event processors. Events captured
# without scope pass the integrations only.
sub _step_error_processors ($self, $event, $capture) {
  my $scope = $capture->scope;
  return $event if !$scope || ref $event->{exception} ne 'HASH';
  return _processed($event, $capture->hint,
    map { ['An error processor', $_] } $scope->error_event_processors->@*);
}

sub _step_integrations ($self, $event, $capture) {
  my $client = $capture->client;
  return _processed($event, $capture->hint,
    map { _integration_processor($_, $client) }
      $self->_processing_integrations->@*);
}

sub _integration_processor ($integration, $client) {
  return [
    ref $integration,
    sub ($event, $hint) {
      $integration->process_event($event, $hint, $client);
    }
  ];
}

sub _step_event_processors ($self, $event, $capture) {
  my $scope = $capture->scope or return $event;
  return _processed($event, $capture->hint,
    map { ['An event processor', $_] } $scope->event_processors->@*);
}

sub _step_global_processors ($self, $event, $capture) {
  return $event if !$capture->scope;
  return _processed($event, $capture->hint,
    map { ['A global event processor', $_] }
      Sentry::Scope::get_global_event_processors()->@*);
}

# Those overriding process_event: the others would return each event as is
has _processing_integrations => sub ($self) {
  Sentry::Integration->overriding($self->integrations, 'process_event');
};

# Each of [$name, $processor]. Undef drops the event; a processor that dies
# or returns no event fails the step, named in the log (see run).
sub _processed ($event, $hint, @processors) {
  for my $processor (@processors) {
    my ($name, $process) = $processor->@*;
    $event = try_catch(
      sub { returned_event($process->($event, $hint)) },
      sub ($error) {
        die Sentry::Client::EventPipeline::Failure->new(
          culprit => $name,
          error   => $error
        );
      }
    ) // return undef;
  }
  return $event;
}

# The parts of the event filled with arbitrary data by the application or
# integrations must not break serialization or bloat the event, e.g. SQL
# statements of breadcrumbs or header values
sub _step_normalize ($self, $event, $capture) {
  my $normalizer = Sentry::Normalizer->for_event($self->options);
  my %normalized = $event->%*;

  for my $key (qw(contexts extra logentry request user)) {
    $normalized{$key} = $normalizer->normalize($normalized{$key})
      if defined $normalized{$key};
  }

  # Each item on its own: the depth limit is meant for the data inside
  $normalized{breadcrumbs}
    = [map { $normalizer->normalize($_) } $event->{breadcrumbs}->@*]
    if ref $event->{breadcrumbs} eq 'ARRAY';

  # Not the application's data, but the envelope header's
  my $sampling_context = _trace_context($event)->{dynamic_sampling_context};
  my $trace            = _trace_context(\%normalized);
  $trace->{dynamic_sampling_context} = $sampling_context
    if ref $sampling_context eq 'HASH'
    && exists $trace->{dynamic_sampling_context};

  # The message of feedback has the limit of the spec (see the step
  # validate), not max_value_length
  my $message = _feedback($event)->{message};
  _feedback(\%normalized)->{message} = $message
    if defined $message && !ref $message && _type($event) eq 'feedback';

  return \%normalized;
}

sub _feedback ($event) {
  my $contexts = $event->{contexts};
  my $feedback = ref $contexts eq 'HASH' && $contexts->{feedback};
  return ref $feedback eq 'HASH' ? $feedback : {};
}

sub _step_scrub ($self, $event, $capture) {
  my $scope = $capture->scope;
  my $scrubber
    = Sentry::DataScrubber->in_effect($self->options,
      $scope ? $scope->session_cookie : ())
    or return $event;
  return $scrubber->event($event);
}

sub _step_before_send ($self, $event, $capture) {
  return $self->_hook(before_send => $event, $capture);
}

sub _step_before_send_feedback ($self, $event, $capture) {
  return $self->_hook(before_send_feedback => $event, $capture);
}

# Feedback as it is sent, after the hooks
sub _step_validate ($self, $event, $capture) {
  my ($valid, $problem) = Sentry::Client::Feedback->validated($event);
  logger->warn("Dropping feedback: $problem") if !$valid;
  return $valid;
}

sub _hook ($self, $name, $event, $capture) {
  my $hook = $self->options->{$name} or return $event;
  return scalar $hook->($event, $capture->hint);
}

use constant _MAX_TAG_VALUE_LENGTH => 200;

# After before_send, which often sets tags. A copy: the callbacks may have
# returned data of others.
#
# Sentry's protocol: tag values are strings of at most 200 characters, longer
# ones are dropped. JSON encoders would send numbers as numbers and
# references to scalars as booleans.
sub _step_tags ($self, $event, $capture) {
  my $tags = $event->{tags};
  return $event if ref $tags ne 'HASH';
  return {
    $event->%*,
    tags => {
      map  { ($_ => _tag_value($tags->{$_})) }
      grep { defined $tags->{$_} } keys $tags->%*
    }
  };
}

sub _tag_value ($value) {
  return $$value ? 'true' : 'false'
    if ref $value eq 'SCALAR'
    || (blessed $value && $value->isa('JSON::PP::Boolean'));

  return truncate("$value", _MAX_TAG_VALUE_LENGTH);
}

# Until Sentry groups perl by the code of the frames, as it does Python.
# After before_send: a fingerprint it sets wins, source lines it removes
# stay out. A copy: before_send may have returned data of its own.
sub _step_grouping ($self, $event, $capture) {
  return $event
    if !$self->options->{group_by_context_line}
    || defined $event->{type}
    || defined $event->{fingerprint};
  my @lines = Sentry::Grouping->context_lines($event) or return $event;
  return { $event->%*, fingerprint => ['{{ default }}', @lines] };
}

# https://develop.sentry.dev/sdk/telemetry/sessions/#session-update-filtering:
# errors dropped by sampling or rate limits count, those dropped by
# processors, ignore_errors and before_send don't
sub _step_session ($self, $event, $capture) {
  $capture->session_update([
    $self->release_health->record_event(
      $capture->scope, $event, message => $capture->is_message
    )
  ]);
  return $event;
}

# The envelope, with the attachments in the hint (before_send may have
# added some as hashes, too) and the dynamic sampling context of the
# event's trace as header
sub _step_send ($self, $event, $capture) {
  my ($sent, $sampling_context)
    = _extract_sampling_context(_with_wrapped_breadcrumbs($event));
  my $max_size = $self->options->{max_attachment_size};
  my @items    = (
    $capture->session_update->@*,
    grep {defined}
      map { _attachment_item($_, $max_size) }
      ($capture->hint->{attachments} // [])->@*
  );
  $self->sender->send_event(without_empty($sent), $sampling_context, @items);
  return $sent;
}

## use critic

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/breadcrumbs/#event-payload:
# the wrapped form the spec recommends
sub _with_wrapped_breadcrumbs ($event) {
  my $breadcrumbs = $event->{breadcrumbs};
  return $event if ref $breadcrumbs ne 'ARRAY';
  my %wrapped = $event->%*;
  delete $wrapped{breadcrumbs};
  $wrapped{breadcrumbs} = { values => $breadcrumbs } if $breadcrumbs->@*;
  return \%wrapped;
}

sub _attachment_item ($given, $max_size) {
  my $attachment = _attachment($given) // return undef;
  return $attachment->to_envelope_item($max_size);
}

sub _attachment ($given) {
  return try_catch(
    sub { Sentry::Attachment->from($given) },
    sub ($error) {
      logger->warn("Ignoring an attachment: $error");
      return undef;
    }
  );
}

# Returns the event without the dynamic sampling context of its trace
# context (see Sentry::Scope->apply_to_event), and that context
sub _extract_sampling_context ($event) {
  my $trace = _trace_context($event);
  return ($event, undef) if !exists $trace->{dynamic_sampling_context};

  my %trace   = $trace->%*;
  my $context = delete $trace{dynamic_sampling_context};
  return (
    { $event->%*, contexts => { $event->{contexts}->%*, trace => \%trace } },
    ref $context eq 'HASH' ? $context : undef
  );
}

sub _trace_context ($event) {
  my $contexts = $event->{contexts};
  my $trace    = ref $contexts eq 'HASH' && $contexts->{trace};
  return ref $trace eq 'HASH' ? $trace : {};
}

sub _with_serialized_stacktrace ($value) {
  my $stacktrace = ref $value eq 'HASH' && $value->{stacktrace};
  return $value
    if !(blessed $stacktrace && $stacktrace->isa('Sentry::Stacktrace'));
  return { $value->%*, stacktrace => $stacktrace->to_payload };
}

sub _apply_options ($self, $event) {
  my $options          = $self->options;
  my $max_value_length = $options->{max_value_length};

  $event->{environment} //= $options->{environment};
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
        } $event->{exception}{values}->@*
      ],
    };
  }

  return;
}

sub _default_contexts () {
  state $os = do {
    local $@;    ## no critic (Variables::RequireInitializationForLocalVars)
    my ($name, undef, $version) = eval { POSIX::uname() };
    +{ name => $name // $^O, version => $version };
  };

  # Copies: before_send may change them
  return (
    runtime => { name => 'perl', version => sprintf('%vd', $^V) },
    os      => {%$os},
  );
}

# A copy down to its packages: the sdk data of the event comes from the
# read-only options, and hooks may change it. Like the official SDKs, only
# integrations that instrument something are listed.
sub _apply_integrations_metadata ($self, $event) {
  my @integrations = Sentry::Integration->active($self->integrations);
  my %sdk          = ($event->{sdk} // {})->%*;
  $sdk{packages} = [map { ref eq 'HASH' ? +{%$_} : $_ } $sdk{packages}->@*]
    if ref $sdk{packages} eq 'ARRAY';
  $sdk{integrations} = [map { ref $_ } @integrations] if @integrations;
  $event->{sdk} = \%sdk;
  return;
}

# The classes and the regexes of ignore_errors, asked for every error
has _ignored_errors => sub ($self) {
  my @ignored = $self->options->{ignore_errors}->@*;
  return {
    classes  => [grep { ref ne 'Regexp' } @ignored],
    patterns => [grep { ref eq 'Regexp' } @ignored],
  };
};

# The captured exception is the last value; those before it are its causes
sub _is_ignored_error ($self, $event, $hint) {
  return !!0 if !_first_exception($event);
  my $exception = $event->{exception}{values}[-1];
  my $original  = $hint->{original_exception};
  my $ignored   = $self->_ignored_errors;

  # Classes of what the event reports, e.g. a string Mojolicious wrapped as
  # the string; isa() is also true for the reference type: "HASH" is meant
  # for die {...}. Objects match their full type as well (e.g.
  # DBIx::Class::Exception[40001]).
  my $reported
    = defined $original
    ? Sentry::Exception->new(thrown => $original)->reported
    : undef;
  return !!1 if any {
    blessed $reported
      ? ($reported->isa($_) && $_ ne reftype $reported)
      || ($exception->{type} // '') eq $_
      : ($exception->{type} // '') eq $_;
  } $ignored->{classes}->@*;

  my @patterns = $ignored->{patterns}->@*;
  return !!0 if !@patterns;

  # Regexes written for messages with the place perl appends still match
  my @messages = (
    $exception->{value} // '',
    defined $original
    ? Sentry::Exception->new(thrown => $original)->message
    : (),
  );
  return !!any {
    my $message = $_;
    any { $message =~ $_ } @patterns;
  } @messages;
}

sub _first_exception ($event) {
  my $exception = $event->{exception};
  return ref $exception eq 'HASH' && ($exception->{values} // [])->[0];
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::EventPipeline - Internal: the way of an event through a client

=head1 SYNOPSIS

  my $pipeline = Sentry::Client::EventPipeline->new(
    options        => $options,
    sender         => $sender,
    release_health => $release_health,
    integrations   => $integrations,
  );
  my $sent = $pipeline->run(\%event,
    Sentry::Client::EventPipeline::Capture->new(client => $client));

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs
the capture methods of L<Sentry::Client>: passes an event through named
steps and returns it as sent, or C<undef> if a step dropped it.

Errors and messages pass, in the order of
L<the spec|https://develop.sentry.dev/sdk/foundations/client/#event-pipeline>:

=over

=item C<defaults>

a copy of the event with the data of the client: sdk, platform, event id,
timestamp, release, environment, dist, server name, runtime and os
contexts, limited message and exception values

=item C<attach_stacktrace>

the stack of the capture, with L<Sentry::SDK/"attach_stacktrace">

=item C<serialize_stacktraces>

the frames as they are sent

=item C<capture_context>

a copy of the scope with the capture context of the hint

=item C<attachments>

the attachments of the hint and the scope, into the hint

=item C<scope>

the data of the scope (L<Sentry::Scope/"apply_to_event">)

=item C<error_processors>, C<event_processors>, C<integrations>, C<global_processors>

the error processors (events with an exception) and event processors of
the scope, L<Sentry::Integration::Base/"process_event"> of the client's
integrations, the global event processors (client report reason
C<event_processor> when one returns C<undef>, C<callback_error> when one
dies or returns no event, with an error in the log naming it)

=item C<ignore_errors>

drops what L<Sentry::SDK/"ignore_errors"> names (C<event_processor>)

=item C<normalize>, C<scrub>

limits of depth and size, and L<Sentry::DataScrubber>

=item C<before_send>

L<Sentry::SDK/"before_send"> (C<before_send> when it returns C<undef>,
C<callback_error> when it dies or returns no event)

=item C<tags>, C<grouping>

tag values as strings, and L<Sentry::SDK/"group_by_context_line">

=item C<session>

counts the event for the session of the scope (see
L<Sentry::Client::ReleaseHealth>): what the developer's filters above
dropped never counts, what sampling drops does. A session the event
crashed goes with it.

=item C<sample_rate>

drops by L<Sentry::SDK/"sample_rate"> (C<sample_rate>), sending a crashed
session alone

=item C<send>

the envelope, with the breadcrumbs wrapped (C<< { values => [...] } >>),
the crashed session, the attachments and the dynamic sampling context, to
the transport

=back

Feedback passes C<defaults>, C<capture_context>, C<attachments>, C<scope>,
C<event_processors>, C<integrations>, C<global_processors>, C<normalize>,
C<scrub>, C<before_send_feedback>, C<validate> (drops feedback that
L<Sentry::Client::Feedback> finds invalid, C<invalid>), C<tags> and
C<send>. A step of the SDK that dies drops the event with an error in the
log naming it (C<internal_sdk_error>); drops are logged with debug, naming
the step. C<< Sentry::Client::EventPipeline->steps($type) >> returns the
names of the steps of C<error> or C<feedback>.

=cut
