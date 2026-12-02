package Sentry::Integration::DieHandler;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

use Sentry::Stacktrace::Registry;

# Perl's string exceptions carry no stack trace. Record it when they are
# thrown, so that capturing them later reports where they were raised.
#
# The exception itself is left untouched: code catching it must not notice
# the SDK (`ref $@`, `$@ eq ...`). A handler installed before is called
# afterwards.
sub setup_once ($self, $add_global_event_processor, $get_current_hub) {
  my $previous = $SIG{__DIE__};

  ## no critic (Variables::RequireLocalizedPunctuationVars)
  $SIG{__DIE__} = sub {
    my ($exception) = @_;

    Sentry::Stacktrace::Registry->record($exception, _frames())
      if defined $exception && !ref $exception;

    return _call_handler($previous, @_);
  };

  return;
}

# Same layout as Mojo::Exception frames; the first frame is the die itself
sub _frames () {
  my @frames;
  my $level = 1;
  while (my @caller = caller($level++)) {
    push @frames, [@caller[0 .. 3]];
  }
  return \@frames;
}

sub _call_handler ($handler, @args) {
  return if !$handler || $handler eq 'DEFAULT' || $handler eq 'IGNORE';

  ## no critic (TestingAndDebugging::ProhibitNoStrict)
  no strict 'refs';
  return ref $handler ? $handler->(@args) : &{$handler}(@args);
}

1;
