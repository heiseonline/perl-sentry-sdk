package Sentry::Integration::Subprocess;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Sentry::Instrumentation      qw(guarded);
use Sentry::Internal::SpanStatus ();

use Exporter                                 qw(import);
use Sentry::Instrumentation::Local           qw(local_elements local_value);
use Sentry::Internal::CallContext            ();
use Sentry::Internal::Phases                 ();
use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Scope                            ();
use Sentry::Internal::Tracing::Baggage       qw(with_sentry_entries);
use Sentry::Internal::SdkIo                  qw(is_sdk_io);

# Its wrappers sit between the application and the code it calls: carp and
# croak report the application's frames, as without the SDK
Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

our @EXPORT_OK = qw(command_description);

use constant {
  _OP              => 'subprocess',
  _ORIGIN_OPEN3    => 'auto.subprocess.ipc_open3',
  _ORIGIN_CMD      => 'auto.subprocess.ipc_cmd',
  _ORIGIN_READPIPE => 'auto.subprocess.readpipe',
  _EXIT_SHIFT      => 8,
  _SIGNAL_MASK     => 127,
  _NOT_STARTED     => -1,
  _OPTION          => qr/\A-{1,2}([A-Za-z][\w.-]*)\z/,
  _ASSIGNMENT      => qr/\A(-{0,2}([A-Za-z_][\w.-]*)=)(.*)\z/s,
  _URL             => qr{\A[A-Za-z][A-Za-z0-9+.-]*://\S+\z},
  _HEADER          => qr/\A([A-Za-z][\w-]*):\s/,

  # A word of a command line: unquoted, escaped and quoted characters up to
  # unquoted white space
  _WORD => qr/(?:[^\s'"\\]|\\.|'[^']*'?|"(?:[^"\\]|\\.)*"?)+/s,

  # Options of user and password (curl, wget and others)
  _USER => { u => 1, user => 1 },

  # curl's short --cookie: cookies as name=value, else a file to read them
  # from
  _COOKIE => { b => 1 },

  # Switches by GNU convention, taking no value even if named like a
  # credential: wget --no-cookies URL, --keep-session-cookies URL
  _SWITCH => qr/\A(?:no|keep|enable|disable|with|without|ignore|skip)-/,

  # Headers carrying credentials that is_sensitive does not recognize
  _PII_HEADERS  => { cookie => 1, 'set-cookie' => 1 },
  _OPEN3_FORKED => '-',

  # Of caller's list: $^H, ${^WARNING_BITS} and %^H follow each other
  _CALLER_FILE      => 1,
  _CALLER_LINE      => 2,
  _CALLER_HINTS     => 8,
  _CALLER_HINT_HASH => 10,
};

sub origin  ($self) {_ORIGIN_OPEN3}
sub origins ($self) { (_ORIGIN_OPEN3, _ORIGIN_CMD, _ORIGIN_READPIPE) }

# Set while a command runs that is recorded as a whole (IPC::Cmd): the
# process it starts through IPC::Open3 gets no second span
our $In_command;    ## no critic (Variables::ProhibitPackageVars)

# An override of readpipe that was there before this one, which this one
# calls instead of perl's
my $Previous_readpipe;

# The phases of readpipe once a client uses the integration: until then,
# the override only runs perl's readpipe
my $Recording;

# Backticks and qx// are compiled into calls of the override: it must exist
# before the application's code is compiled, i.e. when the SDK is loaded,
# not only at init. (Perl's own &CORE::readpipe would cost nothing, but perl
# compiles calls of it into the builtin, which stays when the override
# changes.)
_override_readpipe();

sub _override_readpipe () {
  my $current
    = defined &CORE::GLOBAL::readpipe ? \&CORE::GLOBAL::readpipe : undef;
  return if $current && $current == \&_readpipe;

  $Previous_readpipe = $current;
  no warnings qw(prototype redefine);    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  *CORE::GLOBAL::readpipe = \&_readpipe;
  return;
}

# Installed once, when loaded: installed again, it would call an override
# the application installed later, which may call this one
sub setup_once ($self) {
  $Recording = Sentry::Internal::Phases->new(
    __PACKAGE__,
    __PACKAGE__ . ' readpipe',
    _phases(sub ($command, @) { (_ORIGIN_READPIPE, [$command], \&_status) })
  );
  $self->activate;
  return $self->SUPER::setup_once;
}

sub install ($self) {

  # open2 and open3 both start the process here, whenever the application
  # imported them. open3 assigns the handles it creates to its arguments,
  # the caller's variables: they go as given.
  $self->patch(
    'IPC::Open3',
    'IPC::Open3',
    '_open3',
    _phases(sub (@args) {
      my (undef, undef, undef, undef, @command) = @args;
      return if !@command || ($command[0] // '') eq _OPEN3_FORKED;
      return (_ORIGIN_OPEN3, \@command, sub ($pid = undef) { (pid => $pid) });
    })
  );

  # The ways IPC::Cmd's run runs a command, up to its end
  for my $method (qw(_ipc_run _open3_run _system_run)) {
    $self->patch(
      'IPC::Cmd',
      'IPC::Cmd',
      $method,
      _phases(
        sub ($, $command = undef, @) {
          (
            _ORIGIN_CMD, ref $command eq 'ARRAY' ? $command : [$command],
            \&_status
          );
        }
      )
    );
  }

  return;
}

# The status a command left
sub _status (@) {
  return (status => $?);
}

# Runs a command in a span of op subprocess and records a breadcrumb.
# $command->(@args): its origin, its words, and code telling what is known
# when the call returned (the process id, or the wait status); nothing for
# calls starting no command.
sub _phases ($command) {
  return {
    before => sub ($integration, $context, @args) {
      return if $In_command;
      my ($origin, $words, $outcome) = $command->(@args) or return;
      return $integration->_start($integration->instrumentation($context),
        $origin, $words, $outcome);
    },
    after   => \&_record,
    finally => sub ($integration, $context, $state, $outcome) {
      $state->{instrumentation}->end_span($state->{span}, $outcome);
    },
  };
}

# perl's readpipe, compiled with the lexical pragmas of the caller: its
# warnings (e.g. "Can't exec" only under `use warnings`) and the I/O layers
# of the open pragma, which decode the output. Compiled at the caller's
# file and line, which its messages name: one per place running commands.
# Each string eval is a file of its own, so they are forgotten now and then.
my %Readpipe;    # caller's place and pragmas => readpipe
use constant _MAX_READPIPES => 1000;

sub _core_readpipe ($file, $line, $hints, $warning_bits, $hint_hash) {
  my %hint_hash = ($hint_hash // {})->%*;
  my $key       = join "\0", $file, $line, $hints, $warning_bits // '',
    map {"$_=$hint_hash{$_}"} sort keys %hint_hash;
  my $readpipe = $Readpipe{$key};
  return $readpipe if $readpipe;

  %Readpipe = () if keys %Readpipe >= _MAX_READPIPES;

  # shift instead of a named argument: perl names the variable in its
  # warning about an undefined command, which must not be the SDK's.
  # File names with a quote or a line break cannot be written in #line.
  my $place = $file =~ /["\n]/ ? '' : qq{#line $line "$file"};

  # The application may look at $@ of its last eval after the command
  local $@;                                             ## no critic (Variables::RequireInitializationForLocalVars)
  return $Readpipe{$key} = eval <<~"PERL" // die $@;    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    BEGIN { \$^H = \$hints; %^H = %hint_hash; \${^WARNING_BITS} = \$warning_bits }
    $place
    sub { CORE::readpipe(shift) }
    PERL
}

# Until a client uses the integration, a bare pass-through: goto leaves no
# frame of the SDK, $! and $? stay untouched
sub _readpipe : prototype(_) {    ## no critic (Subroutines::RequireArgUnpacking)
  my @frame    = caller 0;
  my $readpipe = $Previous_readpipe // _core_readpipe(
    @frame[_CALLER_FILE, _CALLER_LINE, _CALLER_HINTS .. _CALLER_HINT_HASH]);
  goto &$readpipe if !$Recording;

  # The command sees $! and $? as the application left them
  my ($errno,       $child_error) = (0+ $!, $?);
  my ($integration, $context)     = _current();
  ($!, $?) = ($errno, $child_error);    ## no critic (Variables::RequireLocalizedPunctuationVars)
  goto &$readpipe if !$integration;
  unshift @_, $Recording, $integration, $context, $readpipe;
  goto &Sentry::Internal::Phases::call;
}

# The integration recording the call, and its context, resolved once at
# the override's entry. Not while perl destroys everything at exit: the
# SDK's objects may be gone.
sub _current () {
  return if is_sdk_io() || ${^GLOBAL_PHASE} eq 'DESTRUCT';
  return guarded(sub {
    my $context     = Sentry::Internal::CallContext->current;
    my $integration = $context->integration(__PACKAGE__);
    return () if !$integration || $integration->is_disabled;
    return ($integration, $context);
  });
}

# The span of a command: the process it starts continues its trace (see
# _trace_env), and gets no second span (IPC::Cmd starting it through
# IPC::Open3)
sub _start ($self, $instrumentation, $origin, $command, $outcome) {
  my $nested      = local_value(\$In_command, 1);
  my $description = command_description($instrumentation->scrubber, $command);
  my $span        = $instrumentation->start_span(
    { op => _OP, description => $description, origin => $origin });
  return {
    instrumentation => $instrumentation,
    description     => $description,
    outcome         => $outcome,
    nested          => $nested,
    span            => $span,
    env             => local_elements(\%ENV, $self->_trace_env($span)->%*),
  };
}

sub _record ($self, $context, $state, $outcome) {
  my ($instrumentation, $span) = $state->@{qw(instrumentation span)};
  my %outcome
    = $outcome->has_returned ? $state->{outcome}->($outcome->result) : ();
  my $data = _data(%outcome);
  $instrumentation->set_attributes($span, _attributes($data));
  $span->set_status(
    Sentry::Internal::SpanStatus->from_failed(_failed(%outcome)))
    if $span && exists $outcome{status};

  $instrumentation->add_breadcrumb({
    type     => _OP,
    category => _OP,
    message  => $state->{description},
    $data->%* ? (data => $data) : (),
  })
    if $self->breadcrumbs;
  return;
}

sub _data (%outcome) {
  my $status = $outcome{status};
  return {
    defined $outcome{pid} ? ('process.pid' => 0+ $outcome{pid}) : (),
    defined $status && $status != _NOT_STARTED && !($status & _SIGNAL_MASK)
    ? ('process.exit.code' => $status >> _EXIT_SHIFT)
    : (),
  };
}

# https://conventions.sentry.dev/attributes/error/#error-type: the exit
# code of a process that failed, which the conventions have no key of its
# own for
sub _attributes ($data) {
  my $code = $data->{'process.exit.code'};
  return {
    defined $data->{'process.pid'}
    ? ('process.pid' => $data->{'process.pid'})
    : (),
    $code ? ('error.type' => "$code") : (),
  };
}

sub _failed (%outcome) {
  return !!$outcome{status};
}

# The trace of the span for the process, in the variables a process using
# a Sentry SDK continues it from (SENTRY_TRACE and SENTRY_BAGGAGE). Without
# if that fails: the span started, which must end.
# Spec: foundations/trace-propagation/#environment-variables
sub _trace_env ($self, $span) {
  return guarded(sub {
    my ($trace_parent, $sampling_context)
      = Sentry::Scope->trace_propagation($span);
    return {
      SENTRY_TRACE   => $trace_parent,
      SENTRY_BAGGAGE => with_sentry_entries(undef, $sampling_context),
    };
  }) // {};
}

# The command as text, credentials filtered: values of options and
# assignments named like one (--password=x, --token x, API_KEY=x), of
# --user/-u and of header arguments (Authorization: ..., Cookie: ...), and
# user info and sensitive query parameters of URLs. Best effort: what a
# program makes of its arguments is up to it (e.g. mysql -psecret).
sub command_description ($scrubber, $command) {
  my $line = $command->@* == 1 && !ref $command->[0];
  my @words
    = $line
    ? ($command->[0] // '') =~ /(\s+|${\ _WORD}|.)/gs
    : map { ref $_ eq 'ARRAY' ? command_description($scrubber, $_) : $_ // '' }
    $command->@*;

  my $previous = '';
  my @shown;
  for my $word (@words) {
    if ($word !~ /\S/) {
      push @shown, $word;
      next;
    }
    my $value = $line ? _unquoted($word) : $word;
    push @shown, _shown_word($scrubber, $value, $previous) // $word;
    $previous = $value;
  }
  return join $line ? '' : ' ', @shown;
}

sub _unquoted ($word) {
  return $word
    =~ s/'([^']*)'?|"((?:[^"\\]|\\.)*)"?|\\(.)/$1 \/\/ $2 \/\/ $3/gesr;
}

# The word to show instead of $value, or undef to show it as it is
sub _shown_word ($scrubber, $value, $previous) {
  my ($option) = $previous =~ _OPTION;
  if (defined $option && $value !~ /\A-/) {
    return FILTERED
      if $option !~ _SWITCH && $scrubber->is_sensitive($option)
      || _COOKIE->{$option} && $value =~ /=/;
    return $value =~ s/:.*/:${\ FILTERED}/sr
      if _USER->{$option} && $value =~ /:/;
  }
  if (my ($header) = $value =~ _HEADER) {
    return "$header: " . FILTERED
      if $scrubber->is_sensitive_http($header) || _PII_HEADERS->{ lc $header };
  }
  if (my ($assigned, $name, $assigned_value) = $value =~ _ASSIGNMENT) {
    return $assigned . FILTERED if $scrubber->is_sensitive($name);
    return $assigned . ($assigned_value =~ s/:.*/:${\ FILTERED}/sr)
      if _USER->{$name} && $assigned_value =~ /:/;
  }
  return $scrubber->url($value) if $value =~ _URL;
  return undef;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::Subprocess - Spans and breadcrumbs for commands the application runs

=head1 DESCRIPTION

Enabled by default. Records the commands the application runs as spans
(op C<subprocess>) and breadcrumbs (category C<subprocess>):

=over

=item * backticks, C<qx//> and C<readpipe>: the span lasts until the
command has ended, with status C<error> and the exit code as C<error.type>
if it failed (the breadcrumb has the exit code as C<process.exit.code>);

=item * L<IPC::Open2>'s C<open2> and L<IPC::Open3>'s C<open3>: the span
covers starting the process, with its id (C<process.pid>); the application
waits for it itself;

=item * L<IPC::Cmd>'s C<run> (with L<IPC::Run>, L<IPC::Open3> or
C<system>, whichever it uses): the span lasts until the command has ended,
with its exit code.

=back

The span is named after the command, with the values of options and
assignments named like credentials (C<--password=...>, C<--token ...>,
C<API_KEY=...>, see L<Sentry::SDK/"denylist">), the password of
C<-u>/C<--user user:password>, cookies of C<-b name=value>, header
arguments like
C<Authorization: ...> and C<Cookie: ...>, and user info and sensitive
query parameters of URLs replaced by C<[Filtered]>, whatever
L<Sentry::SDK/"send_default_pii"> says. Switches (C<--no-...>,
C<--keep-...>, C<--enable-...> and alike) take no value: the word after
them is kept. This is best effort: what a program
makes of its arguments is up to it (C<mysql -psecret> is not recognized),
so keep secrets out of command lines (they are visible in the process list
as well).

The started process gets the trace in the environment variables
C<SENTRY_TRACE> and C<SENTRY_BAGGAGE>, from which SDKs continue it (see
L<trace
propagation|https://develop.sentry.dev/sdk/foundations/trace-propagation/#incoming-propagation>
and L<Sentry::SDK/"init">), so that its events and spans belong to the
trace of the span.

Return values, C<$?>, C<$!>, the calling context, errors and warnings
(with the location of the application's statement) are as without the SDK,
except that perl's warning about an undefined command no longer names the
variable that held it.

=head2 Backticks and qx//

They are recorded through an override of C<readpipe> (C<CORE::GLOBAL::readpipe>),
which perl compiles into the code that is compiled after it was installed,
i.e. after L<Sentry::SDK> was loaded: load it before the code running
commands, e.g. as the first module of the script or in the startup file of
the server. A L<Mojolicious::Lite> file loading the SDK with
C<plugin SentrySDK> loads it too late: perl compiled the routes before the
plugin ran. Add C<use Sentry::SDK;> above them, or start it with
C<perl -MSentry::SDK app.pl daemon>.

The override is installed when the SDK is loaded, also if it is never
initialized or this integration is disabled: perl decides at compile time
whether backticks call an override. Until a client uses the integration,
it only passes the command on to perl's C<readpipe> (or to an override
installed before), with C<goto>, leaving no frame of its own: about half a
microsecond per command, which starts a process (milliseconds). Perl's
C<readpipe> is compiled once per place in the code running commands, with
its pragmas (C<warnings>, C<open>) and at its file and line, so that
warnings, errors and decoding are as without the SDK.

An override installed before by other code (e.g. a mock in tests) is
called by this one; one installed later replaces it.

=head2 Not recorded

C<system> and C<exec> are not: an override of them (C<CORE::GLOBAL::system>,
C<CORE::GLOBAL::exec>) makes perl reject the form with indirect object,
C<system { $program } @args>, in all code compiled after it, which would
break applications and modules using it. Neither are piped C<open>s
(C<open my $fh, '-|', @command>), C<fork>, and C<IPC::Cmd>'s C<run_forked>.

=head1 ATTRIBUTES

See L<Sentry::Integration::Base/"ATTRIBUTES">.

=head1 METHODS

=head2 install

See L<Sentry::Integration::Base/"install">.

=head2 setup_once

See L<Sentry::Integration::Base/"setup_once">.

=head1 FUNCTIONS

=head2 command_description

  my $text = command_description($instrumentation->scrubber,
    ['curl', '--token', $token, $url]);

Internal: the description of a command, a list of the program and its
arguments or a command line, with credentials filtered by C<$scrubber>.

=head1 SPAN ORIGIN

=over

=item origin

The spans of this integration have the origins C<auto.subprocess.readpipe>
(backticks, C<qx//>), C<auto.subprocess.ipc_open3> (C<open2>, C<open3>)
and C<auto.subprocess.ipc_cmd> (see L<Sentry::Integration::Base/"origin">).

=back

=cut
