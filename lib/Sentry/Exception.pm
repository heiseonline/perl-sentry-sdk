package Sentry::Exception;
use Mojo::Base -base, -signatures;

use Data::Dumper ();
use Readonly     qw(Readonly);
use Scalar::Util qw(blessed refaddr);
use Sentry::DataScrubber;
use Sentry::Stacktrace::Registry ();
use Try::Tiny                    qw(catch try);
use overload                     ();

# What Sentry needs to know about a thrown value. Perl lets anything be
# thrown, so everything is found out by duck typing.

Readonly my $MAX_CHAIN_LENGTH => 5;
Readonly my $MAX_DUMP_DEPTH   => 3;

# Accessors of the exception that caused this one
Readonly my @CAUSE_ACCESSORS => qw(cause previous previous_exception);

# Accessors of a Devel::StackTrace: StackTrace::Auto (Throwable),
# Exception::Class
Readonly my @STACK_TRACE_ACCESSORS => qw(stack_trace trace);

has 'thrown';

# Name of the accessor this exception was found through as cause of another
has 'source';

sub type ($self) {
  return ref $self->thrown || 'Error';
}

# The package an exception class lives in is the class itself
sub module ($self) {
  return blessed $self->thrown;
}

sub value ($self) {
  my $thrown = $self->thrown;

  return _strip_stack_trace($thrown // q{}) if !ref $thrown;
  return _dump_reference($thrown)           if !blessed $thrown;
  return _strip_stack_trace(_message($thrown));
}

# Frames in caller() layout, innermost first; undef if unknown
sub caller_frames ($self) {
  my $thrown = $self->thrown;

  return Sentry::Stacktrace::Registry->frames_for($thrown) if !ref $thrown;
  return undef                                             if !blessed $thrown;

  # Mojo::Exception. Its trace() would overwrite the frames.
  if ($thrown->can('frames')) {
    my $frames = _call($thrown, 'frames');
    return _complete_frames($frames->@*) if ref $frames eq 'ARRAY';
  }

  for my $accessor (@STACK_TRACE_ACCESSORS) {
    my $trace = $thrown->can($accessor) && _call($thrown, $accessor);
    next if !blessed $trace || !$trace->can('frames');

    return _complete_frames(try {
      map { [$_->package, $_->filename, $_->line, $_->subroutine] }
        $trace->frames;
    });
  }

  return undef;
}

# Frames of foreign objects may lack what a Sentry frame needs
sub _complete_frames (@frames) {
  my @complete
    = grep { ref eq 'ARRAY' && defined $_->[1] && ($_->[2] // '') =~ /\A\d+\z/ }
    @frames;
  return @complete ? \@complete : undef;
}

sub cause ($self) {
  my $thrown = $self->thrown;
  return undef if !blessed $thrown;

  for my $accessor (@CAUSE_ACCESSORS) {
    next if !$thrown->can($accessor);

    my $cause = _call($thrown, $accessor);
    return __PACKAGE__->new(thrown => $cause, source => $accessor)
      if defined $cause && (ref $cause || length $cause);
  }

  return undef;
}

# This exception followed by its causes, most recent first. Limited, because
# cause chains may be cyclic or arbitrarily long.
sub chain ($self) {
  my @chain = ($self);
  my %seen  = (_identity($self->thrown) => 1);

  while (@chain < $MAX_CHAIN_LENGTH) {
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
  return try { $object->$method } catch {undef};
}

# A message method is the most precise; stringification (overloaded or not)
# describes any object
sub _message ($object) {
  my $message = $object->can('message') && _call($object, 'message');
  return $message if defined $message && !ref $message && $message ne '';

  return try {"$object"} catch { overload::StrVal($object) };
}

# Carp::confess/longmess and Devel::StackTrace append the call stack to the
# message. It is sent as frames anyway, and its arguments would make the
# message differ on every call.
sub _strip_stack_trace ($message) {
  my $call = qr/.* called at .* line \d+/;
  $message =~ s/^\t$call\.?\n?//mg;
  $message =~ s/^Trace begun at .* line \d+\n(?:$call\n?)*//m;
  $message =~ s/\s+\z//;
  return $message;
}

# Unblessed references (`die { code => 42 }`): the structure is all there is
# to tell, but it may contain credentials
sub _dump_reference ($reference) {
  my $scrubbed = Sentry::DataScrubber->new->params(
    _limit_depth($reference, $MAX_DUMP_DEPTH));

  return Data::Dumper->new([$scrubbed])
    ->Indent(1)
    ->Sortkeys(1)
    ->Terse(1)
    ->Useqq(1)
    ->Dump;
}

# Deeply nested structures (e.g. a whole request object) would bloat the
# event, and the internals of objects are none of Sentry's business. Cuts
# cycles, too.
sub _limit_depth ($data, $depth) {
  my $type = ref $data;
  return $data if !$type;

  my $is_container = !blessed $data && ($type eq 'HASH' || $type eq 'ARRAY');
  return "$type(...)" if !$is_container || $depth == 0;

  return [map { _limit_depth($_, $depth - 1) } $data->@*] if $type eq 'ARRAY';
  return { map { ($_ => _limit_depth($data->{$_}, $depth - 1)) }
      keys $data->%* };
}

1;
