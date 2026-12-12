package Sentry::Internal::Exception;
use Sentry::Internal::Base -base;

use Carp                                   qw(croak);
use Data::Dumper                           ();
use List::Util                             qw(any min);
use mro                                    ();
use Scalar::Util                           qw(blessed refaddr);
use Sentry::DataScrubber                   ();
use Sentry::Internal::Logger               qw(logger);
use Sentry::Internal::Normalizer           ();
use Sentry::Internal::Stacktrace           ();
use Sentry::Internal::Stacktrace::Registry ();
use Sentry::Internal::Try                  qw(try_catch);
use overload                               ();

# What Sentry needs to know about a thrown value. Perl lets anything be
# thrown, so everything is found out by duck typing, unless an adapter
# registered for its class knows better (see register_adapter).

use constant _MAX_CHAIN_LENGTH => 5;
use constant _MAX_DUMP_DEPTH   => 3;
use constant _MAX_DUMP_BREADTH => 20;

# Far beyond what Sentry keeps of a value; bounds the work spent on a message
use constant _MAX_MESSAGE_LENGTH => 65_536;

# Accessors of the exception that caused this one
use constant _CAUSE_ACCESSORS => qw(cause previous previous_exception);

# Accessors of a Devel::StackTrace: StackTrace::Auto (Throwable),
# Exception::Class
use constant _STACK_TRACE_ACCESSORS => qw(stack_trace trace);

my %Adapters;    # class => { hook => code }

use constant _ADAPTER_HOOKS => qw(type value frames cause);

sub register_adapter ($package, $class, %hooks) {
  croak 'register_adapter needs a class name'
    if !defined $class || ref $class || $class eq '';
  my %known = map { ($_ => 1) } _ADAPTER_HOOKS;
  for my $hook (sort keys %hooks) {
    croak "Unknown hook $hook of the adapter of $class" if !$known{$hook};
    croak "The hook $hook of the adapter of $class is no code reference"
      if ref $hooks{$hook} ne 'CODE';
  }
  croak "The adapter of $class has no hooks" if !%hooks;

  # Per hook: an application refining one aspect keeps the SDK's others
  $Adapters{$class}->@{ keys %hooks } = values %hooks;
  return;
}

# The class and code of the hook of the most specific class in the thrown
# object's inheritance that has one: an adapter of a subclass may refine
# only some aspects. Empty if none has.
sub _adapter_hook ($self, $hook) {
  my $class = blessed $self->reported // return;
  for my $ancestor (mro::get_linear_isa($class)->@*) {
    my $code = ($Adapters{$ancestor} // next)->{$hook} // next;
    return ($ancestor, $code);
  }
  return;
}

# What the hook answers, empty if there is none or it dies. Hooks are
# foreign code; the logger keeps one failing for every exception of its
# class from flooding the log.
sub _call_adapter ($self, $hook) {
  my ($class, $code) = $self->_adapter_hook($hook) or return;
  return try_catch(
    sub { $code->($self) },
    sub ($error) {
      my $described = ref $error ? _message($error) : $error;
      logger->error(
        "The $hook hook of the exception adapter of $class failed: $described",
        __PACKAGE__
      );
      return;
    }
  );
}

sub _adapted ($self, $hook) {
  my ($answer) = $self->_call_adapter($hook);
  return defined $answer && !ref $answer ? $answer : undef;
}

has 'thrown';

# Name of the accessor this exception was found through as cause of another
has 'source';

# What the event tells of: the thrown value, or the exception it was made
# of and says no more than (see Sentry::Internal::Stacktrace::Registry's
# record_wrapping), which may be wrapped itself. Mojolicious wraps strings in
# Mojo::Exception objects, which would group and title them unlike the same
# failure elsewhere (e.g. under FastCGI); CGI::Application's message around
# a callback's exception has the same stack for every callback.
has reported => (
  is      => 'lazy',
  default => sub ($self) {
    return Sentry::Internal::Stacktrace::Registry->innermost($self->thrown);
  }
);

# What scrubs the dump of an unblessed reference: that of the client's
# options for an event, else by the defaults
has scrubber => (is => 'lazy', default => sub { Sentry::DataScrubber->new });

# Value and message of an unblessed reference
has _dump => (
  is      => 'lazy',
  default => sub ($self) {
    _dump_reference($self->scrubber, $self->reported);
  }
);

# An integration may know more than the class (e.g. the SQLSTATE of the DBI
# error an object of DBIx::Class stands for)
sub type ($self) {
  my $reported = $self->reported;
  return Sentry::Internal::Stacktrace::Registry->type_for($reported)
    // (ref $reported ? $self->_adapted('type') // ref $reported : 'Error');
}

# The package an exception class lives in is the class itself
sub module ($self) {
  return blessed $self->reported;
}

sub value ($self) {
  my $thrown = $self->reported;
  return $self->_dump if ref $thrown && !blessed $thrown;
  return $self->_adapted('value')
    // without_place($self->message, frames => $self->caller_frames);
}

# The value with the place perl appended, as the application sees it
sub message ($self) {
  my $thrown = $self->reported;
  return $self->_dump if ref $thrown && !blessed $thrown;
  return _strip_stack_trace(ref $thrown ? _message($thrown) : $thrown // q{});
}

# Frames in caller() layout, innermost first; undef if unknown. Found once:
# the value needs them, too, and finding them runs foreign code (adapters,
# stack trace and frames methods).
sub caller_frames ($self) { return $self->_caller_frames }

has _caller_frames =>
  (is => 'lazy', default => sub ($self) { $self->_found_caller_frames });

sub _found_caller_frames ($self) {
  my $thrown = $self->reported;
  return $self->_recorded_frames if !blessed $thrown;

  my $frames  = $self->_call_adapter('frames');
  my $adapted = ref $frames eq 'ARRAY' && _complete_frames($frames->@*);
  return $adapted if $adapted;

  # Mojo::Exception keeps frames in caller() layout, with the lines of
  # templates. Asked first: its trace() would overwrite them; one made
  # without has none.
  if (try_catch(sub { $thrown->isa('Mojo::Exception') }, sub ($) {0})) {
    my $own   = $self->_own_frames or return $self->_recorded_frames;
    my $throw = $self->_missing_throw($own);
    return $throw ? [$throw, $own->@*] : $own;
  }

  for my $accessor (_STACK_TRACE_ACCESSORS) {
    my $trace = $thrown->can($accessor) && _call($thrown, $accessor);
    next if !blessed $trace || !$trace->can('frames');

    my $complete = _complete_frames(try_catch(
      sub {
        # evaltext tells eval blocks from eval strings; frames of other
        # classes than Devel::StackTrace's may lack it
        map { [
          $_->package, $_->filename, $_->line, $_->subroutine, undef, undef,
          $_->can('evaltext') ? $_->evaltext : undef
        ] } $trace->frames;
      },
      sub ($) { () }
    ));
    return $complete if $complete;
  }

  # Where the die handler saw it thrown. A frames method of another class
  # is no contract: it may rebuild the stack from text and miss the place
  # of the throw. It is asked only for an object not seen thrown.
  return $self->_recorded_frames || $self->_own_frames;
}

# Frames in caller() layout from the object's frames method, if it has one
sub _own_frames ($self) {
  my $thrown = $self->reported;
  return undef if !$thrown->can('frames');
  my $frames = _call($thrown, 'frames');
  return ref $frames eq 'ARRAY' ? _complete_frames($frames->@*) : undef;
}

# Of frames in caller() layout: file, line, called subroutine
use constant _CALLED      => Sentry::Internal::Stacktrace::CALLER_SUBROUTINE;
use constant _CALL_FIELDS => (1, 2, _CALLED);

# Mojo::Exception->throw of Mojolicious up to 8.18 traced from the caller
# of the throwing subroutine on. The recorded throw has the call of throw;
# its frames in the exception class's code are left out, as the object's
# own frames leave them out. Only the next frame is compared: frames of
# the object may be folded (see Sentry::Integration::HiddenFrames), then
# it keeps them as they are.
sub _missing_throw ($self, $own) {
  my $recorded = $self->_recorded_frames or return undef;
  my %class_code
    = map { ($_ => 1) } mro::get_linear_isa(blessed $self->reported)->@*;
  my @from_throw = $recorded->@*;
  shift @from_throw while @from_throw && $class_code{ $from_throw[0][0] // '' };

  my ($throw, $caller) = @from_throw;
  my ($called_class) = ($throw && $throw->[_CALLED] // '') =~ /\A(.+)::/s;
  return undef
    if !$caller
    || !$class_code{ $called_class // '' }
    || !_is_same_call($caller, $own->[0]);
  return $throw;
}

sub _is_same_call ($frame, $other) {
  return !any { ($frame->[$_] // '') ne ($other->[$_] // '') } _CALL_FIELDS;
}

sub _recorded_frames ($self) {
  return Sentry::Internal::Stacktrace::Registry->frames_for($self->reported);
}

# Frames of foreign objects may lack what a Sentry frame needs
sub _complete_frames (@frames) {
  my @complete
    = grep { ref eq 'ARRAY' && defined $_->[1] && ($_->[2] // '') =~ /\A\d+\z/ }
    @frames;
  return @complete ? \@complete : undef;
}

# Whether this throw was reported (with $unit, in that unit, see
# Sentry::Internal::Stacktrace::Registry->mark_reported), also as the string
# a die handler wrapped. Strings have no identity: only the die handler,
# recording every throw, tells one from an equal message reported before;
# without it, a recurring error would count as reported.
sub is_reported ($self, $unit = undef) {
  return any { _is_reported_throw($_, $unit) } $self->thrown, $self->reported;
}

sub _is_reported_throw ($thrown, $unit) {
  return Sentry::Internal::Stacktrace::Registry->is_reported($thrown, $unit)
    && (ref $thrown
      || Sentry::Internal::Stacktrace::Registry->frames_for($thrown));
}

# The variables of the frames where the exception was thrown, see
# Sentry::Internal::Stacktrace::LocalVariables
sub local_variables ($self) {
  return Sentry::Internal::Stacktrace::Registry->variables_for($self->reported);
}

sub cause ($self) {
  my $thrown = $self->reported;
  return undef if !blessed $thrown;

  my ($adapted, $source) = $self->_call_adapter('cause');
  return __PACKAGE__->new(
    thrown   => $adapted,
    source   => $source,
    scrubber => $self->scrubber
  ) if _has_cause($adapted);

  for my $accessor (_CAUSE_ACCESSORS) {
    next if !$thrown->can($accessor);

    my $cause = _call($thrown, $accessor);
    return __PACKAGE__->new(
      thrown   => $cause,
      source   => $accessor,
      scrubber => $self->scrubber
    ) if _has_cause($cause);
  }

  return undef;
}

sub _has_cause ($cause) {
  return defined $cause && (ref $cause || length $cause);
}

# This exception followed by its causes, most recent first. Limited, because
# cause chains may be cyclic or arbitrarily long.
sub chain ($self) {
  my @chain = ($self);
  my %seen  = (_identity($self->thrown) => 1);

  while (@chain < _MAX_CHAIN_LENGTH) {
    my $cause = $chain[-1]->cause or last;
    last if $seen{ _identity($cause->thrown) }++;
    push @chain, $cause;
  }

  return @chain;
}

sub _identity ($thrown) {
  return ref $thrown ? refaddr $thrown : "string:$thrown";
}

# Methods of foreign objects must not break capturing
sub _call ($object, $method) {
  return try_catch(sub { $object->$method }, sub ($) {undef});
}

# A message method is the most precise (some classes name it get_message,
# and stringify with more than the message); stringification (overloaded
# or not) describes any object
sub _message ($object) {
  for my $method (grep { $object->can($_) } qw(message get_message)) {
    my $message = _call($object, $method);
    return $message if defined $message && !ref $message && $message ne '';
  }
  return try_catch(sub {"$object"}, sub ($) { overload::StrVal($object) });
}

# Carp::confess/longmess and Devel::StackTrace append the call stack to the
# message. It is sent as frames anyway, and its arguments would make the
# message differ on every call.
#
# Messages are arbitrary data, so the work must stay linear in their length:
# they are cut first, and lines are recognized by anchored checks instead of
# regexes like /.* called at .* line \d+/, which backtrack quadratically.
sub _strip_stack_trace ($message) {
  my @kept;
  my $in_trace = 0;
  for my $line (split /\n/, substr($message, 0, _MAX_MESSAGE_LENGTH)) {
    if (_is_trace_start($line)) {
      $in_trace = 1;
      next;
    }

    next if _is_propagated($line);
    my $is_call = _is_call($line);
    next if $is_call && ($in_trace || $line =~ /\A\t/);
    $in_trace = 0;
    push @kept, $line;
  }

  return join("\n", @kept) =~ s/\s+\z//r;
}

# The place perl appends to a message without newline: " at FILE line N.",
# with ", <FH> line N." after reading from a file handle (see
# Sentry::Instrumentation::Patcher's location_pattern). It is in the frames,
# and would make the value differ per line, as the values of other
# languages never do. A message ending like that by itself cannot be told
# apart. Without the dot it may be the application's text (e.g. "at
# config.ini line 12"): it is a place only if the class is known to name it
# so (dot_optional, see autodie's adapter), or if it is that of one of the
# frames the exception was thrown with, as classes naming the place of
# their throw themselves do (e.g. DBIx::Class::Exception via
# DBIx::Class::Carp). A file name containing " at " is cut there, but in
# parentheses: code generated with a "#line" directive names its
# declaration so ("accessor X (defined at FILE line N)"). Matched on the
# reversed last line: anchored at its start, the lazy file name ends at
# the last " at " outside parentheses (nested once, as a file name in
# parentheses of the declaration), else at the last one, in linear time.
use constant _REVERSED_PLACE => qr/
  \A(?:\d+[ ](?:enil|knuhc)[ ]>[^<\n]*<[ ],)?(\d+)[ ]enil
  [ ](?|((?:\)(?:[^()\n]|\)[^()\n]*+\()*+\(|[^()\n])+?)|(.+?))[ ]ta[ ]/x;

sub without_place ($message, %options) {
  my $reversed = reverse substr($message, rindex($message, "\n") + 1);
  my $dot      = length(($reversed =~ /\A(\.?)/)[0]);
  my ($line, $file)
    = map { scalar reverse } substr($reversed, $dot) =~ _REVERSED_PLACE
    or return $message;
  my $length = $+[0];
  return $message
    if !$dot
    && !$options{dot_optional}
    && !_is_place_of_frames($file, $line, $options{frames});

  my $kept
    = substr($message, 0, length($message) - $dot - $length) =~ s/\s+\z//r;
  return length $kept ? $kept : $message;
}

sub _is_place_of_frames ($file, $line, $frames) {
  return any { $_->[1] eq $file && $_->[2] eq $line } ($frames // [])->@*;
}

# "Trace begun at FILE line N" of Devel::StackTrace
sub _is_trace_start ($line) {
  return rindex($line, 'Trace begun at ', 0) == 0 && $line =~ / line \d+\z/;
}

# "main::f(ARGS) called at FILE line N", with a tab and a final dot from Carp
sub _is_call ($line) {
  return index($line, ' called at ') >= 0 && $line =~ / line \d+\.?\z/;
}

# "\t...propagated at FILE line N." perl appends to $@ for a die without
# arguments
sub _is_propagated ($line) {
  return
    rindex($line, "\t...propagated at ", 0) == 0 && $line =~ / line \d+\.\z/;
}

# Unblessed references (`die { code => 42 }`): the structure is all there is
# to tell, but it may contain credentials
sub _dump_reference ($scrubber, $reference) {
  my $scrubbed = $scrubber->data(_limit_depth($reference, _MAX_DUMP_DEPTH));

  return Data::Dumper->new([$scrubbed])
    ->Indent(1)
    ->Sortkeys(1)
    ->Terse(1)
    ->Useqq(1)
    ->Dump;
}

# Deep or wide structures (e.g. a whole request object) would bloat the
# event, and the internals of objects are none of Sentry's business. Tied
# containers are not read: their methods may do anything (e.g. I/O), as
# may listing the keys of a hash the application iterates with each.
# Cuts cycles, too.
sub _limit_depth ($data, $depth) {
  my $type = ref $data;
  return $data if !$type;

  my $is_container = !blessed $data && ($type eq 'HASH' || $type eq 'ARRAY');
  return "$type(...)" if !$is_container || $depth == 0;

  if ($type eq 'ARRAY') {
    return "$type(tied)" if tied $data->@*;
    my $last   = min($#$data, _MAX_DUMP_BREADTH - 1);
    my @dumped = map { _limit_depth($_, $depth - 1) } @$data[0 .. $last];
    push @dumped, Sentry::Internal::Normalizer::CUT if $last < $#$data;
    return \@dumped;
  }

  return "$type(tied)" if tied $data->%*;
  return "$type(...)"  if Sentry::Internal::Normalizer::is_iterated($data);
  my ($keys, $more)
    = Sentry::Internal::Normalizer::first_keys($data, _MAX_DUMP_BREADTH);
  my %dumped = map { ($_ => _limit_depth($data->{$_}, $depth - 1)) } $keys->@*;
  $dumped{'...'} = Sentry::Internal::Normalizer::CUT if $more;
  return \%dumped;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Exception - Internal: what Sentry needs to know about a thrown value

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Finds
type, message, module, stack frames and causes of whatever was thrown, for
the exception values of an event (see L<Sentry::SDK/"capture_exception">).
Objects are asked by duck typing: a C<message> method, or their
stringification; the frames of L<Mojo::Exception>, a
L<Devel::StackTrace> from C<stack_trace> or C<trace> (L<Throwable>,
L<Exception::Class>), else where the die handler saw the exception thrown
(see L<Sentry::Integration::DieHandler>), and only for an object it did not
see thrown, frames in C<caller()> layout from a C<frames> method; the cause
from C<cause>, C<previous> or C<previous_exception>. Adapters registered
for a class know better.

=head1 METHODS FOR INTEGRATIONS

=head2 register_adapter

  Sentry::Internal::Exception->register_adapter(
    'Template::Exception',
    type => sub ($exception) { ... },
  );

Registers how exceptions of a class (and its subclasses) are described,
so that integrations describe the exceptions of their libraries.
Each hook gets the L<Sentry::Internal::Exception>, whose
C<reported> is the thrown object. A hook returning undef (or an empty
list), or dying, knows nothing: the SDK finds out by itself, as for any
object. For each hook, that of the closest class in the object's
inheritance that has one applies. Registering a class again replaces the
hooks given, and keeps the others.

=over

=item type

The type, e.g. C<Template::Exception[file]>; by default the class.

=item value

The value, the title of the issue; by default the message without the
place perl appended (see L</without_place>).

=item frames

The frames where it was thrown, innermost first, in C<caller()> layout.
Frames lacking file or line are left out; none left counts as undef.

=item cause

The exception that caused this one and the name of what it was found
through (the C<source> of the chained exception).

=back

=head2 is_reported

  return if Sentry::Internal::Exception->new(thrown => $error)->is_reported;
  return if $exception->is_reported(Sentry::Scope->get_isolation_scope);

Whether this throw of the exception, or of the string it wraps (see
L</"DESCRIPTION">), has been captured, e.g. by another integration that
saw it first. Without a unit, captured anywhere; with a unit (e.g. an
isolation scope), captured in it, see C<mark_reported> of
C<Sentry::Internal::Stacktrace::Registry>: an object living longer than a
request may be reported by every request. Marked without a unit, it does
not count as reported in a unit.

A string counts only if the die handler recorded its throw: an equal
message thrown again is a new error. If the die handler did not see the
new throw (e.g. code with a C<local $SIG{__DIE__}>), it is taken for the
earlier one and counts as reported. A string captured before it was ever
thrown counts as reported for its next throw (C<capture_exception($e);
die $e>). An object counts as long as it lives, unless the die handler
saw it thrown anew.

=head2 without_place

  Sentry::Internal::Exception::without_place($message, dot_optional => 1);
  Sentry::Internal::Exception::without_place($message,
    frames => $exception->caller_frames);

The message without the place perl appends (C< at FILE line N.>). With
C<dot_optional>, also without the final dot, as L<autodie> names it. With
C<frames> (in C<caller()> layout), also without the final dot if file and
line are those of one of the frames, as classes naming the place of their
throw do.

=cut
