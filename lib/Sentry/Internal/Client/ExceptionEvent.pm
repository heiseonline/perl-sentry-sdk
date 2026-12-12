package Sentry::Internal::Client::ExceptionEvent;
use Sentry::Internal::Base -base;

use Sentry::DataScrubber         ();
use Sentry::Internal::Exception  ();
use Sentry::Internal::JSON       qw(false true);
use Sentry::Internal::Stacktrace ();
use Sentry::Severity             ();

# The Sentry::Internal::Client::Core whose stack traces and local
# variables the event gets
has core => (required => 1);

# Whether an exception whose throw is unknown gets the stack of the capture.
# Code catching whatever fails (e.g. an event loop) has the same stack for
# every error, by which Sentry would group them all into one issue; without
# a stack, it groups by type and value.
has capture_site_stack => (default => 1);

# The exception and its causes become exception values, oldest first. A
# chain is linked by exception_id/parent_id, the most recent one has id 0.
sub event ($self, $exception, $hint = undef) {
  my %mechanism = (type => 'generic', (($hint // {})->{mechanism} // {})->%*);
  $mechanism{handled} = ($mechanism{handled} // 1) ? true : false;

  my @chain = Sentry::Internal::Exception->new(
    thrown   => $exception,
    scrubber => Sentry::DataScrubber->of_options($self->core->get_options),
  )->chain;
  my @values;
  for my $id (0 .. $#chain) {
    my $value = $self->_exception_value($chain[$id], $id == 0);

    $value->{mechanism}
      = { %mechanism, @chain > 1 ? (exception_id => $id) : () };
    $value->{mechanism}->@{qw(type source parent_id)}
      = ('chained', $chain[$id]->source, $id - 1)
      if $id > 0;

    unshift @values, $value;
  }

  return {
    event_id  => $hint && $hint->{event_id},
    level     => ($hint && $hint->{level}) || Sentry::Severity::ERROR,
    exception => { values => \@values },
  };
}

sub _exception_value ($self, $exception, $is_captured) {
  my $stacktrace = $self->_stacktrace_of($exception, $is_captured);
  my $module     = $exception->module;
  return {
    type  => $exception->type,
    value => $exception->value,
    defined $module                        ? (module     => $module)     : (),
    $stacktrace && $stacktrace->frames->@* ? (stacktrace => $stacktrace) : (),
  };
}

# Without a known stack the best we have is the capturing call site, which
# an exception of other languages would have in its traceback, too
sub _stacktrace_of ($self, $exception, $is_captured) {
  my $core   = $self->core;
  my $frames = $exception->caller_frames
    or return $is_captured
    && $self->capture_site_stack ? $core->current_stacktrace : undef;

  my $local_variables = $core->local_variables;
  return Sentry::Internal::Stacktrace->new(
    caller_frames   => $frames,
    local_variables => $local_variables
      && $local_variables->admit($exception->local_variables),
    $core->stacktrace_options,
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Client::ExceptionEvent - Internal: the event of an exception

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Backs
C<Sentry::Internal::Client::Core-E<gt>event_from_exception>, and the events of integrations
catching whatever fails (e.g. L<Sentry::Integration::MojoIOLoop>), which
leave out the stack of the capture (C<< capture_site_stack => 0 >>).

=cut
