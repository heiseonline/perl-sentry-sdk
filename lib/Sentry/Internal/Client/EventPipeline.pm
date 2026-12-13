package Sentry::Internal::Client::EventPipeline;
use Sentry::Internal::Base -base;

use Sentry::Internal::Type                           qw(instance_of);
use List::Util                                       qw(any);
use POSIX                                            ();
use Scalar::Util                                     qw(blessed reftype);
use Sentry::Attachment                               ();
use Sentry::Internal::Client::EventPipeline::Failure ();
use Sentry::Internal::Clock                          ();
use Sentry::DataScrubber                             ();
use Sentry::Internal::Scope::Trace                   ();
use Sentry::Envelope::Item                           ();
use Sentry::Internal::Event                          ();
use Sentry::Internal::Exception                      ();
use Sentry::Internal::Hook                           qw(returned_event);
use Sentry::Internal::Id::Event                      ();
use Sentry::Internal::Logger                         qw(logger);
use Sentry::Internal::Normalizer                     ();
use Sentry::Internal::Random                         qw(random);
use Sentry::Scope                                    ();
use Sentry::Internal::Transport::ClientReports qw(BEFORE_SEND CALLBACK_ERROR
  EVENT_PROCESSOR INTERNAL_SDK_ERROR INVALID SAMPLE_RATE);
use Sentry::Internal::Try qw(try_catch);

# What a client does with an event, from the capture to the envelope, as
# named steps, in the order of the spec's event pipeline
# (https://develop.sentry.dev/sdk/foundations/client/#event-pipeline): the
# data of the client and the scope, the processors, ignore_errors,
# before_send, the session, sampling, and the envelope. The developer's
# filters come before the session, which counts what sampling drops.
# The event is a Sentry::Internal::Event, which knows its fields; hooks and
# processors get it as plain data (see Sentry::Internal::Event/through). Each step
# returns the event, changed or not, or undef to drop it. A step that dies
# drops it as well: the step's name is in the log and the reason it gives
# goes into the client reports.

# The client's options (Sentry::Options), its Sentry::Internal::Client::Sender,
# Sentry::Internal::ReleaseHealth and integrations
has options => (required => 1, isa => instance_of('Sentry::Options'));
has sender =>
  (required => 1, isa => instance_of('Sentry::Internal::Client::Sender'));
has release_health =>
  (required => 1, isa => instance_of('Sentry::Internal::ReleaseHealth'));
has integrations =>
  (required => 1, isa => instance_of('Sentry::Internal::Client::Integrations'));

# Of the item types: errors and messages, and feedback, which is neither
# filtered nor sampled and gets no stack trace or grouping of errors
my %STEPS_OF = (
  Sentry::Internal::ItemType::EVENT->value => [
    qw(defaults attach_stacktrace capture_context attachments scope
      error_processors event_processors integrations global_processors
      ignore_errors normalize scrub before_send grouping session sample_rate
      send)
  ],
  Sentry::Internal::ItemType::FEEDBACK->value => [
    qw(defaults capture_context attachments scope
      event_processors integrations global_processors normalize scrub
      before_send_feedback validate send)
  ],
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
  my $method = "step_$name";
  die "No method for the event step $name\n" if !__PACKAGE__->can($method);
  return {
    name   => $name,
    method => $method,
    drops  => $REASONS{$name}{drops},
    fails  => $REASONS{$name}{fails} // INTERNAL_SDK_ERROR,
  };
}

# The names of the steps events of the item $type (event or feedback) pass
sub steps ($class, $type) {
  return map { $_->{name} } $PIPELINES{$type}->@*;
}

# $event: a Sentry::Internal::Event, or its data (see Sentry::Internal::Event/from_hash).
# Returns the event as sent, or undef if it was dropped.
sub run ($self, $event, $capture) {
  $event = $self->_event_of($event) // return undef;
  for my $step ($PIPELINES{ $event->item_type->value }->@*) {
    my ($name, $method) = $step->@{qw(name method)};
    my $given = $event;
    my $failed;
    $event = try_catch(
      sub { _returned($self->$method($event, $capture)) },
      sub ($error) {
        my ($culprit, $reason)
          = Sentry::Internal::Client::EventPipeline::Failure->of($error, $name);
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

# Data that is no event (e.g. given to capture_event) counts as error
sub _event_of ($self, $given) {
  return $given if blessed $given && $given->isa('Sentry::Internal::Event');
  return try_catch(
    sub { Sentry::Internal::Event->from_hash($given) },
    sub ($error) {
      logger->error("Dropping the event: $error");
      $self->sender->record_lost_event(INVALID,
        Sentry::Internal::DataCategory::ERROR);
      return undef;
    }
  );
}

sub _returned ($event) {
  die "it returned no event\n"
    if defined $event
    && !(blessed $event && $event->isa('Sentry::Internal::Event'));
  return $event;
}

sub _discard ($self, $reason, $event) {
  $self->sender->record_lost_item($reason,
    Sentry::Envelope::Item->new(type => $event->item_type));
  return undef;
}

# The steps, called by name (see _step)

sub step_ignore_errors ($self, $event, $capture) {
  return $self->_is_ignored_error($event, $capture->hint) ? undef : $event;
}

# After the session: errors dropped to save quota count for release health,
# and a crash is sent without its event (see the step session)
sub step_sample_rate ($self, $event, $capture) {
  my $rate = $self->options->{sample_rate};
  return $event if $rate >= 1 || random() < $rate;
  my @session_update = $capture->session_update->@*;
  $self->sender->send_items(@session_update) if @session_update;
  return undef;
}

# The data of the client: what the event has stays, but the sdk
sub step_defaults ($self, $event, $capture) {
  my $options = $self->options;
  return $event->update(sdk => $self->_sdk_metadata, platform => 'perl')->fill(
    event_id => $capture->hint->{event_id}
      // Sentry::Internal::Id::Event->generate->to_string,
    timestamp   => Sentry::Internal::Clock::now(),
    environment => $options->environment,
    dist        => $options->dist,
    release     => $options->release || undef,
    server_name => $options->server_name,
  )->fill_contexts(_default_contexts());
}

# A synthetic exception with the stack of the capture for messages, see
# Sentry::Internal::Event::Error/with_synthetic_exception
sub step_attach_stacktrace ($self, $event, $capture) {
  return $event
    if !$self->options->{attach_stacktrace} || !$event->lacks_stacktrace;

  my $stacktrace = $capture->core->current_stacktrace;
  return $event if !$stacktrace->frames->@*;
  return $event->with_synthetic_exception($stacktrace);
}

# The capture context (e.g. of capture_exception) applies to this event
# only: to a copy of the scope
sub step_capture_context ($self, $event, $capture) {
  my $context = $capture->hint->{capture_context} or return $event;
  $capture->scope(
    ($capture->scope // Sentry::Scope->new)->clone->update($context));
  return $event;
}

# Those given in the hint (e.g. to capture_feedback), then the scope's,
# into the hint, where before_send sees them. One with
# wrong arguments must not cost the event.
sub step_attachments ($self, $event, $capture) {
  my ($hint, $scope) = ($capture->hint, $capture->scope);
  $hint->{attachments} = [
    grep {defined} map { _attachment($_) } ($hint->{attachments} // [])->@*,
    $scope ? $scope->attachments->@* : ()
  ];
  return $event;
}

sub step_scope ($self, $event, $capture) {
  my $scope = $capture->scope or return $event;
  return $event->through(sub ($data) {
    $scope->apply_to_event($data);
  });
}

# The processors as the spec orders them, those of the scope first, then
# the global ones: the error processors and event processors of the
# scope, the integrations, the global event processors. Events captured
# without scope pass the integrations only.
sub step_error_processors ($self, $event, $capture) {
  my $scope = $capture->scope;
  return $event if !$scope || !$event->thrown_exceptions;
  return _processed($event, $capture->hint,
    map { ['An error processor', $_] } $scope->error_event_processors->@*);
}

sub step_integrations ($self, $event, $capture) {
  my $client = $capture->core->client;
  return _processed($event, $capture->hint,
    map { _integration_processor($_, $client) }
      $self->integrations->overriding('process_event')->@*);
}

sub _integration_processor ($integration, $client) {
  return [
    ref $integration,
    sub ($event, $hint) {
      $integration->process_event($event, $hint, $client);
    }
  ];
}

sub step_event_processors ($self, $event, $capture) {
  my $scope = $capture->scope or return $event;
  return _processed($event, $capture->hint,
    map { ['An event processor', $_] } $scope->event_processors->@*);
}

sub step_global_processors ($self, $event, $capture) {
  return $event if !$capture->scope;
  return _processed($event, $capture->hint,
    map { ['A global event processor', $_] }
      Sentry::Scope::get_global_event_processors()->@*);
}

# Each of [$name, $processor], in turn with the event as plain data. Undef
# drops the event; a processor that dies or returns no event fails the
# step, named in the log (see run).
sub _processed ($event, $hint, @processors) {
  return $event if !@processors;
  return $event->through(sub ($data) {
    for my $processor (@processors) {
      my ($name, $process) = $processor->@*;
      $data = try_catch(
        sub { returned_event($process->($data, $hint)) },
        sub ($error) {
          die Sentry::Internal::Client::EventPipeline::Failure->new(
            culprit => $name,
            error   => $error
          );
        }
      ) // return undef;
    }
    return $data;
  });
}

sub step_normalize ($self, $event, $capture) {
  return $event->normalize(
    Sentry::Internal::Normalizer->for_event($self->options));
}

sub step_scrub ($self, $event, $capture) {
  my $scope = $capture->scope;
  my $scrubber
    = Sentry::DataScrubber->in_effect($self->options,
      $scope ? $scope->session_cookie : ())
    or return $event;
  return $event->through(sub ($data) {
    $scrubber->event($data);
  });
}

sub step_before_send ($self, $event, $capture) {
  return $self->_hook(before_send => $event, $capture);
}

sub step_before_send_feedback ($self, $event, $capture) {
  return $self->_hook(before_send_feedback => $event, $capture);
}

# Feedback as it is sent, after the hooks
sub step_validate ($self, $event, $capture) {
  my ($valid, $problem) = $event->validate;
  logger->warn("Dropping feedback: $problem") if !$valid;
  return $valid;
}

sub _hook ($self, $name, $event, $capture) {
  my $hook = $self->options->$name or return $event;
  return $event->through(
    sub ($data) { returned_event(scalar $hook->($data, $capture->hint)) });
}

# Until Sentry groups perl by the code of the frames, as it does Python.
# After before_send: a fingerprint it sets wins, source lines it removes
# stay out.
sub step_grouping ($self, $event, $capture) {
  return $event if !$self->options->{group_by_context_line};
  return $event->group_by_context_lines;
}

# https://develop.sentry.dev/sdk/telemetry/sessions/#session-update-filtering:
# errors dropped by sampling or rate limits count, those dropped by
# processors, ignore_errors and before_send don't
sub step_session ($self, $event, $capture) {
  $capture->session_update([
    $self->release_health->record_event(
      $capture->scope, $event, message => $capture->is_message
    )
  ]);
  return $event;
}

# The envelope, with the attachments in the hint (before_send may have
# added some as hashes, too) and, for an event linked by the scope's trace
# (see Sentry::Scope/apply_to_event), its dynamic sampling context as
# header: never a field of the event
sub step_send ($self, $event, $capture) {
  my $max_size = $self->options->{max_attachment_size};
  my @items    = (
    $capture->session_update->@*,
    grep {defined}
      map { _attachment_item($_, $max_size) }
      ($capture->hint->{attachments} // [])->@*
  );
  my $scope = $capture->scope;

  # Of the client capturing: no need to look its core up again
  my $sampling_context
    = $scope
    && Sentry::Internal::Scope::Trace::dynamic_sampling_context_of($scope,
      $capture->core, $event->trace_id);
  $self->sender->send_event($event, $sampling_context, @items);
  return $event;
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
# read-only options, and hooks may change it. Only integrations that
# instrument something are listed.
sub _sdk_metadata ($self) {
  my @integrations = $self->integrations->active;
  my %sdk          = ($self->sender->sdk // {})->%*;
  $sdk{packages} = [map { ref eq 'HASH' ? +{%$_} : $_ } $sdk{packages}->@*]
    if ref $sdk{packages} eq 'ARRAY';
  $sdk{integrations} = [map { ref $_ } @integrations] if @integrations;
  return \%sdk;
}

# The classes and the regexes of ignore_errors, asked for every error
has _ignored_errors => (
  is      => 'lazy',
  default => sub ($self) {
    my @ignored = $self->options->ignore_errors->@*;
    return {
      classes  => [grep { ref ne 'Regexp' } @ignored],
      patterns => [grep { ref eq 'Regexp' } @ignored],
    };
  }
);

sub _is_ignored_error ($self, $event, $hint) {
  my $exception = $event->captured_exception or return !!0;
  my $original  = $hint->{original_exception};
  my $ignored   = $self->_ignored_errors;

  # Classes of what the event reports, e.g. a string Mojolicious wrapped as
  # the string; isa() is also true for the reference type: "HASH" is meant
  # for die {...}. Objects match their full type as well (e.g.
  # DBIx::Class::Exception[40001]).
  my $thrown = defined $original
    ? Sentry::Internal::Exception->new(
      thrown   => $original,
      scrubber => Sentry::DataScrubber->of_options($self->options)
    )
    : undef;
  my $reported = $thrown && $thrown->reported;
  return !!1 if any {
    blessed $reported
      ? ($reported->isa($_) && $_ ne reftype $reported)
      || ($exception->{type} // '') eq $_
      : ($exception->{type} // '') eq $_;
  } $ignored->{classes}->@*;

  my @patterns = $ignored->{patterns}->@*;
  return !!0 if !@patterns;

  # Regexes written for messages with the place perl appends still match
  my @messages = ($exception->{value} // q{}, $thrown ? $thrown->message : ());
  return !!any {
    my $message = $_;
    any { $message =~ $_ } @patterns;
  } @messages;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::EventPipeline - Internal: the way of an event through a client

=head1 SYNOPSIS

  my $pipeline = Sentry::Internal::Client::EventPipeline->new(
    options        => $options,
    sender         => $sender,
    release_health => $release_health,
    integrations   => $integrations,
  );
  my $sent = $pipeline->run(\%event,    # or a Sentry::Internal::Event
    Sentry::Internal::Client::EventPipeline::Capture->new(core => $core));

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs
the capture methods of C<Sentry::Internal::Client::Core>: passes an event (a
L<Sentry::Internal::Event>, made of the data given) through named steps and returns
it as sent, or C<undef> if a step dropped it. Data that is no event is
dropped (C<invalid>). Hooks, processors and the scope get the event as
plain data.

Errors and messages pass, in the order of
L<the spec|https://develop.sentry.dev/sdk/foundations/client/#event-pipeline>:

=over

=item C<defaults>

the data of the client: sdk, platform, event id, timestamp, release,
environment, dist, server name, runtime and os contexts

=item C<attach_stacktrace>

the stack of the capture as synthetic exception of a message, with
L<Sentry::SDK/"attach_stacktrace">

=item C<capture_context>

a copy of the scope with the capture context of the hint

=item C<attachments>

the attachments of the hint and the scope, into the hint

=item C<scope>

the data of the scope (L<Sentry::Scope/"apply_to_event">)

=item C<error_processors>, C<event_processors>, C<integrations>, C<global_processors>

the error processors (events with a thrown exception) and event processors of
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

=item C<grouping>

L<Sentry::SDK/"group_by_context_line">

=item C<session>

counts the event for the session of the scope (see
L<Sentry::Internal::ReleaseHealth>): what the developer's filters above
dropped never counts, what sampling drops does. A session the event
crashed goes with it.

=item C<sample_rate>

drops by L<Sentry::SDK/"sample_rate"> (C<sample_rate>), sending a crashed
session alone

=item C<send>

the envelope (see L<Sentry::Internal::Event/"to_envelope">), with the crashed
session, the attachments and the dynamic sampling context of the scope's
trace if the event is linked by it, to the transport

=back

Feedback passes C<defaults>, C<capture_context>, C<attachments>, C<scope>,
C<event_processors>, C<integrations>, C<global_processors>, C<normalize>,
C<scrub>, C<before_send_feedback>, C<validate> (drops feedback that
L<Sentry::Internal::Event::Feedback> finds invalid, C<invalid>) and C<send>. A step
of the SDK that dies drops the event with an error in the
log naming it (C<internal_sdk_error>); drops are logged with debug, naming
the step. C<< Sentry::Internal::Client::EventPipeline->steps($type) >> returns the
names of the steps of the item type C<event> or C<feedback>. Each step is
the method C<step_$name>, which a subclass or a test may replace.

=cut
