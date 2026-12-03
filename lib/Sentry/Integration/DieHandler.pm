package Sentry::Integration::DieHandler;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::Stacktrace           ();
use Sentry::Stacktrace::Registry ();

# Perl's string exceptions carry no stack trace. Record it when they are
# thrown, so that capturing them later reports where they were raised.
#
# The exception itself is left untouched: code catching it must not notice
# the SDK (`ref $@`, `$@ eq ...`). A handler installed before is called
# afterwards.
my $Handler;    # ours, once installed

sub setup_once ($self, $add_global_event_processor) {
  $Handler = _handler_before($SIG{__DIE__});
  $SIG{__DIE__} = $Handler;                         ## no critic (Variables::RequireLocalizedPunctuationVars)
  $self->activate;
  return;
}

sub _handler_before ($previous) {
  return sub {
    my ($exception) = @_;

    # The innermost frame is the die itself
    Sentry::Stacktrace::Registry->record($exception,
      Sentry::Stacktrace->from_caller->caller_frames)
      if defined $exception && !ref $exception;

    return _call_handler($previous, @_);
  };
}

# Code that sets a die handler of its own for a while hides ours, e.g.
# Plack::Middleware::StackTrace, which plackup enables in development. Runs
# $code with ours in front of the handler in effect.
sub in_front ($class, $code) {
  my $current = $SIG{__DIE__};
  return $code->()
    if !$Handler
    || $class->is_disabled
    || (ref $current && $current == $Handler);

  local $SIG{__DIE__} = _handler_before($current);
  return $code->();
}

sub _call_handler ($handler, @args) {
  return if !$handler || $handler eq 'DEFAULT' || $handler eq 'IGNORE';

  ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no strict 'refs';
  return ref $handler ? $handler->(@args) : &{$handler}(@args);
}

1;
