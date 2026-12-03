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
sub setup_once ($self, $add_global_event_processor) {
  my $previous = $SIG{__DIE__};

  ## no critic (Variables::RequireLocalizedPunctuationVars)
  $SIG{__DIE__} = sub {
    my ($exception) = @_;

    # The innermost frame is the die itself
    Sentry::Stacktrace::Registry->record($exception,
      Sentry::Stacktrace->from_caller->caller_frames)
      if defined $exception && !ref $exception;

    return _call_handler($previous, @_);
  };
  $self->activate;

  return;
}

sub _call_handler ($handler, @args) {
  return if !$handler || $handler eq 'DEFAULT' || $handler eq 'IGNORE';

  ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no strict 'refs';
  return ref $handler ? $handler->(@args) : &{$handler}(@args);
}

1;
