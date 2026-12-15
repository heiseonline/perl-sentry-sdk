package Sentry::Instrumentation;
use Sentry::Internal::Base -base;

use Exporter qw(import);
use List::Util qw(first);
use Scalar::Util qw(weaken);
use Sentry::Internal::CallContext ();
use Sentry::Internal::Guard ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Normalizer ();
use Sentry::Scope ();
use Sentry::Internal::Stacktrace ();
use Sentry::Internal::Tracing::SpanStart ();
use Sentry::Internal::Transport::ClientReports qw(NO_PARENT_SPAN);
use Sentry::Internal::Try qw(try_catch);
use Sentry::Internal::DataCategory ();
use Sentry::Internal::SpanStatus ();
use Sentry::Internal::Process ();

# Its frames sit between the application and the code it calls: carp,
# croak and DBIx::Class report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);
Sentry::Internal::Base::hide_from_dbix_class_carp(__PACKAGE__);

our @EXPORT_OK = qw(guarded guarded_callback run_in_span);

# Of the integration recording with it (see Sentry::Integration::Base)
has origin => (default => 'auto');
has tracing => (default => true);
has breadcrumbs => (default => true);

# The context it is bound to (see for_call), whose client's options apply;
# unbound, the one in effect when asked
sub context($self) {
  return Sentry::Internal::CallContext->current if !$self->{_bound};
  return $self->{_context} // Sentry::Internal::CallContext->of_no_client;
}

# A copy recording the calls of $context: the integration's
# instrumentation is shared by the clients using it
sub for_call($self, $context) {
  my $bound = bless { %$self, _bound => true, _context => $context }, ref $self;

  # The context keeps what it bound (see Sentry::Internal::CallContext)
  weaken $bound->{_context};
  return $bound;
}

# Runs SDK code on behalf of the application: an error is logged, not thrown.
# Not in global destruction: perl may have destroyed the SDK's objects
# already, and callbacks of the application's objects still run.
sub guarded($code) {
  return undef if ${^GLOBAL_PHASE} eq 'DESTRUCT';
  return try_catch($code, sub ($error) {
    logger->error("Sentry::SDK failed: $error");
    return undef;
  });
}

# For SDK code a server or the application calls back, e.g. when it closes
# the body of a response: guarded, and $! and $? stay what the caller left,
# as it may check them after its call. Not every guarded code does this:
# reading $! costs a strerror, and the SDK's API and wrappers keep them
# already. Copied first: local would clear them.
sub guarded_callback($code) {
  my @caller = (0 + $!, $?);
  local ($!, $?) = @caller;
  return guarded($code);
}

# https://develop.sentry.dev/sdk/telemetry/spans/#client-reports: an
# instrumented call outside of any span gets none, which the client report
# counts as no_parent_span, $spans of them. Not if there would be none
# anyway.
sub parent_span($self, $spans = 1) {
  return $self->_parent_span_of({}, $spans);
}

# The parent_span if spans started in it are recorded, else undef: in a
# trace not recorded (e.g. sampled out) the span of an instrumented call
# would carry nothing but its parent's trace, yet cost most of what the SDK
# adds to the call. Its $spans count as discarded with the root.
sub recording_parent($self, $spans = 1) {
  return undef if !$self->tracing;
  return guarded(sub {
    my $parent = $self->_active_parent({}, $spans) or return undef;
    return $self->records_in($parent, $spans) ? $parent : undef;
  });
}

# Whether spans started in $parent are recorded; if not, $spans of them
# count as discarded
sub records_in($self, $parent, $spans = 1) {
  my $standing = Sentry::Internal::Tracing::SpanStart::standing_parent($parent);
  return true if $standing->is_recording;
  $standing->count_discarded($spans);
  return false;
}

sub _parent_span_of($self, $span_context, $spans = 1) {
  return undef if !$self->tracing;
  return guarded(sub { $self->_active_parent($span_context, $spans) });
}

# Unguarded, for the phases of a wrapper, which run in an eval anyway
sub _active_parent($self, $span_context, $spans = 1) {
  my $parent = Sentry::Scope->get_active_span;
  return $parent if $parent;
  my $core = $self->context->core;
  return undef if !$core->is_tracing_enabled;
  $core->record_lost_event(
    NO_PARENT_SPAN,
    Sentry::Internal::DataCategory::SPAN,
    $spans,
  );
  $self->_report_no_parent($span_context);
  return undef;
}

# The count says that spans are lost, not where: work running outside of
# any root span (e.g. a job runner's loop) is found by its caller. Once per
# op and origin: it is the same code over and over.
{
  my %reported;
  Sentry::Internal::Process->register_test_reset(
    Sentry::Internal::Process::RESET_WARNINGS,
    __PACKAGE__,
    sub { %reported = () },
  );

  sub _report_no_parent($self, $span_context) {
    my ($op, $origin) =
      ref $span_context eq 'HASH'
        ? ($span_context->{op}, $span_context->{origin})
        : ();
    $origin //= $self->origin;
    my $key = join "\0", $origin, $op // '';
    return if $reported{$key} || !logger->is_logging(__PACKAGE__);
    $reported{$key} = true;

    my @frames = $self->_frames_inner_first(
      Sentry::Internal::Stacktrace->frames_from_caller,
    );
    my $frame = _application_frame(@frames) // $frames[0];
    logger->log(
      'No parent span for ' .
        (defined $op ? "op $op (origin $origin)" : "origin $origin") .
        ($frame
          ? ' at ' .
            $frame->filename .
            ' line ' .
            ($frame->line // '?') .
            (defined $frame->function ? ' in ' . $frame->function : '')
          : '') .
        ': its spans are dropped; start a root span around such work',
      __PACKAGE__,
    );
    return;
  }
}

# Calls $code in the caller's context, inside a child span of the current
# span if tracing is enabled. The span is finished in any case, with status
# error if $code dies; the exception passes unchanged.
# $on_finish->($span, $error, @result) records breadcrumbs and response data.
# Failures of the SDK are logged and never reach the application.
sub in_span($self, $span_context, $code, $on_finish = undef) {
  return $self->in_child_span(
    $self->_parent_span_of($span_context),
    $span_context,
    $code,
    $on_finish,
  );
}

# Like in_span, with the span active while $code runs: spans and errors of
# what it calls (e.g. the requests of a transport, nested templates) belong
# to it. An active span forks the current scope itself; without span (none
# in a trace not recorded) $code runs in the caller's.
sub in_active_span($self, $span_context, $code, $on_finish = undef) {
  return $self->_in_span(
    $self->_parent_span_of($span_context),
    $span_context,
    true,
    $code,
    $on_finish,
  );
}

# Like in_span, with the span a child of $parent (if any) instead of the
# current span, e.g. to nest spans of one call
sub in_child_span($self, $parent, $span_context, $code, $on_finish = undef) {
  return $self->_in_span($parent, $span_context, false, $code, $on_finish);
}

# Both: active, a child of $parent
sub in_active_child_span(
  $self,
  $parent,
  $span_context,
  $code,
  $on_finish = undef,
) {
  return $self->_in_span($parent, $span_context, true, $code, $on_finish);
}

sub _in_span($self, $parent, $span_context, $active, $code, $on_finish) {
  my $span =
    $parent &&
    $self->tracing &&
    guarded(sub { $self->_start_span($parent, $span_context, $active) });
  return run_in_span($span, $code, $on_finish);
}

# Calls $code->($span) in the caller's context and finishes $span (if any)
# as in_span does, also for a span the application started
sub run_in_span($span, $code, $on_finish = undef) {
  # Finishes the span while perl unwinds, without catching the exception:
  # a rethrow would call the application's die handler once more
  my $guard =
    ($span || $on_finish) &&
    Sentry::Internal::Guard->new(\&_unwound, $span, $on_finish);

  my $want = wantarray;
  my @result;
  if ($want) {
    @result = $code->($span);
  } elsif (defined $want) {
    $result[0] = $code->($span);
  } else {
    $code->($span);
  }
  return $want ? @result : $result[0] if !$guard;
  $guard->dismiss;

  # What the code left in $!, $?, $@ and $. (e.g. a failed connect, the
  # status of a command) is what the application checks, not what the SDK
  # or its hooks leave
  {
    my @code = ($!, $?, $@);
    local ($!, $?, $@, $.) = (@code, $.);
    _finish($span, $on_finish, false, undef, @result);
  }
  return $want ? @result : $result[0];
}

# For the phases of a wrapper (see Sentry::Integration::Base's patch),
# which start the span before the call and end it after: a child of the
# active span, or of $parent; undef if there is none or tracing is off.
# { op, description, data, parameterized, origin } as the integrations
# describe their calls become name and attributes, the data scrubbed.
# Parameterized forms (e.g. a query with its literals as ?) are attributes
# set as they are:
# https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization-in-the-sdk
sub start_span($self, $span_context) {
  return undef if !$self->tracing;
  my $parent = $self->_active_parent($span_context) or return undef;
  return $self->_start_span($parent, $span_context, false);
}

sub start_active_span($self, $span_context) {
  return undef if !$self->tracing;
  my $parent = $self->_active_parent($span_context) or return undef;
  return $self->_start_span($parent, $span_context, true);
}

sub start_child_span($self, $parent, $span_context) {
  return undef if !$parent || !$self->tracing;
  return $self->_start_span($parent, $span_context, false);
}

sub start_active_child_span($self, $parent, $span_context) {
  return undef if !$parent || !$self->tracing;
  return $self->_start_span($parent, $span_context, true);
}

# Ends $span (if any) as the call of $outcome (a
# Sentry::Instrumentation::Outcome) ended: with status error if it failed
# and nothing set another status
sub end_span($self, $span, $outcome) {
  return if !$span;
  $span->set_status(Sentry::Internal::SpanStatus::ERROR)
    if $outcome->has_failed && !$span->has_status;
  $span->end;
  return;
}

# None in a trace not recorded, see recording_parent
sub _start_span($self, $parent, $span_context, $active) {
  return undef if !$self->records_in($parent);

  $span_context = $span_context->() if ref $span_context eq 'CODE';
  # Many calls have no data (e.g. templates): nothing to scrub
  my $data = $span_context->{data};
  my %attributes = (
    $data && $data->%* ? $self->scrubbed_attributes($data)->%* : (),
    ($span_context->{parameterized} // {})->%*,
    'sentry.origin' => $span_context->{origin} // $self->origin,
    defined $span_context->{op} ? ('sentry.op' => $span_context->{op}) : (),
  );
  return Sentry::Internal::Tracing::SpanStart::start(
    Sentry::Scope->get_current_scope,
    {
      name => $span_context->{description} // $span_context->{op} // '',
      parent_span => $parent,
      active => $active,
      attributes => \%attributes,
    },
    $self->context->client,
  );
}

sub _unwound($failed, $error, $span, $on_finish) {
  return _finish($span, $on_finish, $failed, $error);
}

sub _finish($span, $on_finish, $failed, $error, @result) {
  guarded(sub { $on_finish->($span, $error, @result) }) if $on_finish;
  guarded(sub {
    $span->set_status(Sentry::Internal::SpanStatus::ERROR)
      if $failed && !$span->has_status;
    $span->end;
  }) if $span;
  return;
}

# Attributes found while or after the call ran (e.g. of its response),
# scrubbed. Does nothing without span.
sub set_attributes($self, $span, $attributes) {
  return if !$span || !$span->is_recording;
  $span->set_attributes($self->scrubbed_attributes($attributes));
  return;
}

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing:
# what integrations collect is scrubbed when they record it, what the
# application sets is sent as it set it. Like the extra data of events:
# normalized first (no cycles, objects as their string or TO_JSON data).
sub scrubbed_attributes($self, $attributes) {
  my $normalized = Sentry::Internal::Normalizer->for_attributes(
    $self->context->options,
  )->normalize_attributes($attributes);
  return $self->scrubber->event_data($normalized);
}

# Breadcrumbs belong to the unit of work (e.g. the request), like those of
# Sentry::SDK->add_breadcrumb. Their message and data are scrubbed, but
# for the parameterized ones in { parameterized => { message, data } }.
# Does nothing if the integration records no breadcrumbs.
sub add_breadcrumb($self, $breadcrumb, $hint = undef) {
  return if !$self->breadcrumbs;

  # None while the call's client is not active, as the spec says
  my $context = $self->context;
  return if !$context->client->is_active;

  my %breadcrumb = $breadcrumb->%*;
  my $parameterized = delete $breadcrumb{parameterized} // {};
  my $scrubbed = $self->scrubber->breadcrumb(\%breadcrumb);
  if ($parameterized->%*) {
    $scrubbed = { $scrubbed->%* };
    $scrubbed->{message} = $parameterized->{message}
      if exists $parameterized->{message};
    $scrubbed->{data} = {
      ($scrubbed->{data} // {})->%*,
      $parameterized->{data}->%*,
    } if $parameterized->{data};
  }
  # By the options of the call's client (before_breadcrumb,
  # max_breadcrumbs), even if a later part of it runs under another
  Sentry::Scope->get_isolation_scope->breadcrumb_buffer->add(
    $scrubbed,
    $hint,
    $context->options,
  );
  return;
}

# What scrubs the data integrations collect: one configured by the options
# denylist, pii_denylist, send_default_pii and max_request_body_size, with
# the session cookie of the request served and @sensitive_names. The option
# event_scrubber is for what the application sets on events.
sub scrubber($self, @sensitive_names) {
  return $self->context->scrubber(@sensitive_names);
}

# https://develop.sentry.dev/sdk/telemetry/traces/#enabledbquerysource and
# #enablehttprequestsource: the same attributes, the function's name fully
# qualified, so that it holds the package
sub add_code_source($self, $span, $caller_frames) {
  my $frame = _application_frame($self->_frames_inner_first($caller_frames)) or
    return;

  my %source = (
    'code.file.path' => $frame->filename,
    'code.line.number' => $frame->line,
    'code.function.name' => $frame->function,
  );
  $span->set_attribute($_ => $source{$_})
    for grep { defined $source{$_} } sort keys %source;
  return;
}

# The frames of a stack trace, without the SDK's
sub _frames_inner_first($self, $caller_frames) {
  my $stacktrace = Sentry::Internal::Stacktrace->new(
    caller_frames => $caller_frames,
    $self->context->core->stacktrace_options,
    include_source_context => false,
  );
  return reverse $stacktrace->frames->@*;
}

# The innermost of the application's code. Code of string evals counts as
# the application's (see Sentry::Internal::Stacktrace::Origin), also that
# of libraries such as HTTP::Tiny, whose get and friends are made with one:
# it names no file to go to.
sub _application_frame(@frames) {
  return first { $_->in_app && $_->filename !~ /\A\(eval [0-9]+\)\z/ } @frames;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Instrumentation - What integrations record, scrubbed

=head1 SYNOPSIS

  package My::Integration::Foo;
  use parent 'Sentry::Integration::Base';
  use feature 'signatures';
  no warnings 'experimental::signatures';

  sub install($self) {
    $self->patch('Foo', 'Foo', 'fetch', {
      before => sub ($integration, $context, $foo, $key) {
        return $integration->instrumentation($context)->start_span({
          op => 'cache.get',
          description => $key,
        });
      },
      finally => sub ($integration, $context, $span, $outcome) {
        $integration->instrumentation($context)->end_span($span, $outcome);
      },
    });
  }

=head1 DESCRIPTION

The
building block every integration records its calls with: spans,
breadcrumbs and attributes. What it records is scrubbed when it is
recorded (see
L<user-set data|https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing>),
by a L<Sentry::DataScrubber> configured by the options of the current
client; what the application sets itself is sent as it set it.

The families of integrations have building blocks of their own:
L<Sentry::Instrumentation::HttpClient> (outgoing HTTP requests) and
L<Sentry::Instrumentation::Db> (queries) are built on this one;
L<Sentry::Instrumentation::Cache> (functions for cache operations) and
L<Sentry::Instrumentation::Web::Request> (requests served) stand apart. An integration gets its building block from
L<Sentry::Integration::Base/"instrumentation">.

=head1 STABILITY

This module and those under it (L<Sentry::Instrumentation::HttpClient>,
L<Sentry::Instrumentation::Db>, L<Sentry::Instrumentation::Db::Sql>,
L<Sentry::Instrumentation::Cache>, L<Sentry::Instrumentation::Patcher> and
C<Sentry::Instrumentation::Web::*>) are public API: the building blocks of
the SDK's integrations, for integrations of other libraries alike. What
their documentation describes changes incompatibly only with a new major
version of the SDK; undocumented methods and those starting with an
underscore are not part of it. Modules under C<Sentry::Internal::> never
are (see L<Sentry::SDK/"PUBLIC API">).

=head1 ATTRIBUTES

=head2 origin

The origin of the spans, see
L<trace origin|https://develop.sentry.dev/sdk/telemetry/traces/trace-origin/>.
Default: C<auto>.

=head2 tracing

Record spans. Default: true.

=head2 breadcrumbs

Record breadcrumbs. Default: true.

=head1 FUNCTIONS

=head2 guarded

  use Sentry::Instrumentation qw(guarded);
  my $result = guarded(sub { ... });

Runs SDK code on behalf of the application: an error is logged, not
thrown, and the result is undef.

=head2 guarded_callback

  my $body = My::Body->new(on_close => sub {
    guarded_callback(sub { $request->release });
  });

Like L</guarded>, for code a server or the application calls back (e.g.
when it closes the body of a response, or in a cleanup handler):
afterwards, C<$!> and C<$?> are what the caller left, whatever the code
left in them, as the caller may check them after its call.

=head1 METHODS

=head2 context

  my $send_default_pii = $instrumentation->context->options->send_default_pii;

The context of the call the instrumentation records (see
L<Sentry::Integration::Base/"instrumentation">): C<client> and C<options>
(the client's L<Sentry::Options>) of the client making the call, which
apply to all it records, also in callbacks that run later (e.g. the
response of an asynchronous request). Otherwise opaque.

=head2 for_call

  my $instrumentation = $configured->for_call($context);

A copy recording the call of C<$context>; what
L<Sentry::Integration::Base/"instrumentation"> returns.

=head2 parent_span

  my $parent = $instrumentation->parent_span;
  my $parent = $instrumentation->parent_span($spans);

The active span, the parent of the span (or of C<$spans> spans) of an
instrumented call; undef if L</tracing> is off or there is none. Without
one, while the client traces, the client report counts the spans not
started as C<no_parent_span> (see
L<client reports|https://develop.sentry.dev/sdk/telemetry/spans/#client-reports>),
and debug output names the caller, once per op and origin.

=head2 recording_parent

  my $parent = $instrumentation->recording_parent or return;
  my $parent = $instrumentation->recording_parent($spans);

The L</parent_span> if the spans started in it are recorded; undef if not,
e.g. in a trace sampled out. The question to ask before describing a call:
in a trace that is not recorded an instrumented call gets no span, as it
would carry nothing but the trace of its parent (which outgoing requests
and errors get from the active span all the same). The C<$spans> (default:
1) not started count as discarded in the client report, with the reason
of the trace, once its root span ends, like the root itself (or
C<no_parent_span> without parent, as for L</parent_span>).

=head2 records_in

  my $parent = $instrumentation->parent_span or return;
  ...    # what tells how many spans the call gets
  return if !$instrumentation->records_in($parent, $spans);

Whether spans started in C<$parent> are recorded, for a call that must do
some work between L</parent_span> and the question; if not, the C<$spans>
(default: 1) count as discarded as for L</recording_parent>.

=head2 in_span

  my @result = $instrumentation->in_span(\%span_context, $code, $on_finish);

Calls C<< $code->($span) >> in the caller's context, inside a child span of
the L</parent_span> (C<$span> is undef without one, and in a trace not
recorded, see L</recording_parent>). C<%span_context>
describes the call as C<op>, C<description> (the span's name), C<data>
(attributes, scrubbed), C<parameterized> (attributes holding a
parameterized form, e.g. a query with its literals as C<?>, set as they
are, see
L<https://develop.sentry.dev/sdk/foundations/data-scrubbing/#parameterization-in-the-sdk>)
and C<origin> (default: L</"origin">). It may be a code reference
returning them: it is called only for a span that is recorded, so that a
call in a trace sampled out does not describe itself for nothing. The span ends
in any case, with status C<error> if C<$code> dies and no status was set.
The exception is not caught: the span ends while perl unwinds the stack, so
the application's C<$SIG{__DIE__}> runs once per C<die>, as without the
SDK. C<< $on_finish->($span, $error, @result) >> records breadcrumbs and
response attributes, before the span ends; failures in it are logged.
C<$error> is the exception C<$code> died with, if perl tells (it does not
for one ending the program while the die handler is disabled). C<$!> and
C<$?> are left as C<$code> left them.

=head2 run_in_span

  use Sentry::Instrumentation qw(run_in_span);
  my @result = run_in_span($span, $code, $on_finish);

A function: calls C<< $code->($span) >> and ends C<$span> as L</"in_span">
does, for a span already started (e.g. by L<Sentry::SDK/"start_span">).
C<$span> and C<$on_finish> may be undef.

=head2 in_active_span

Like L</"in_span">, but the span is the active one while C<$code> runs:
spans and errors of the code it calls belong to it. The span forks the
current scope for that time; without span, C<$code> runs in the caller's.

=head2 in_child_span

  my @result = $instrumentation->in_child_span(
    $parent,
    \%span_context,
    $code,
    $on_finish,
  );

Like L</"in_span">, but the span is a child of C<$parent> instead; without
C<$parent> there is no span. For nested spans of one call, e.g. a
C<cache.get> span around the C<db.query> span of the command.

=head2 in_active_child_span

  my @result = $instrumentation->in_active_child_span(
    $parent,
    \%span_context,
    $code,
    $on_finish,
  );

Like L</in_child_span>, with the span active like in L</in_active_span>.

=head2 start_span

  before => sub ($integration, $context, @args) {
    return $integration->instrumentation($context)->start_span(\%span_context);
  },

A child span of the L</parent_span>, not active, described like in
L</in_span>; undef without parent, in a trace not recorded (see
L</recording_parent>) or with L</tracing> off. For the phases
of L<Sentry::Integration::Base/"patch">, which start the span before the
call and end it with L</end_span> after; started last in C<before>, as a
span started before a failure there would never end.

=head2 start_active_span

Like L</start_span>, but the span is the active one until it ends: spans
and errors of the code called meanwhile belong to it.

=head2 start_child_span

  my $span = $instrumentation->start_child_span($parent, \%span_context);

Like L</start_span>, but a span of C<$parent> (a L<Sentry::Tracing::Span>,
or a L<Sentry::Tracing::NoopSpan>). Undef without C<$parent>, or if
spans started in it are not recorded. Also for
calls that do not end where they start, e.g. requests answered in a
callback; end it with L<Sentry::Tracing::Span/"end">.

=head2 start_active_child_span

Like L</start_child_span>, with the span active like in
L</start_active_span>.

=head2 end_span

  finally => sub ($integration, $context, $span, $outcome) {
    $integration->instrumentation($context)->end_span($span, $outcome);
  },

Ends the span (if any) of a call that ended as the
L<Sentry::Instrumentation::Outcome> tells: with status C<error> if it
failed and no other status was set.

=head2 set_attributes

  $instrumentation->set_attributes($span, \%attributes);

Sets attributes found during or after the call, scrubbed. Does nothing
without a span that is recorded.

=head2 scrubbed_attributes

  my $scrubbed = $instrumentation->scrubbed_attributes(\%attributes);

The attributes as L</set_attributes> sets them: normalized, then scrubbed
like the extra data of events (see L<Sentry::DataScrubber/"event_data">).

=head2 add_breadcrumb

  $instrumentation->add_breadcrumb(\%breadcrumb, \%hint);

Adds a breadcrumb to the isolation scope, with its message and data
scrubbed (see L<Sentry::DataScrubber/"breadcrumb">). Parameterized forms
in C<< parameterized => { message => $text, data => \%data } >> replace
the message and are added to the data as they are. Does nothing unless
L</breadcrumbs> is on.

=head2 scrubber

  my $scrubber = $instrumentation->scrubber(@sensitive_names);

The L<Sentry::DataScrubber> for what the integration collects, configured
by the options L<Sentry::SDK/"denylist">, L<Sentry::SDK/"pii_denylist">,
L<Sentry::SDK/"send_default_pii"> and
L<Sentry::SDK/"max_request_body_size"> of the client making the call, with
the session cookie of the request served and C<@sensitive_names>.

=head2 add_code_source

  $instrumentation->add_code_source(
    $span,
    Sentry::Internal::Stacktrace->frames_from_caller,
  );

Adds the innermost frame of the application's code (see
L<Sentry::SDK/"in_app_include, in_app_exclude">) among C<$caller_frames>
(frames in the layout of C<caller>, as
C<< Sentry::Internal::Stacktrace->frames_from_caller >> returns them) to the span, as
C<code.file.path>, C<code.line.number> and C<code.function.name> (fully
qualified, e.g. C<My::Repository::find>), the attributes
L<enableDbQuerySource|https://develop.sentry.dev/sdk/telemetry/traces/#enabledbquerysource>
and
L<enableHttpRequestSource|https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource>
name. Frames are cheap to take where the code runs; resolving them costs
more, so that it is done only for spans that need it.

=cut
