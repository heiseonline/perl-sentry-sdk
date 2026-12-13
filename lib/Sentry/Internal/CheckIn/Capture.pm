package Sentry::Internal::CheckIn::Capture;
use Sentry::Internal::Base;

use Carp ();
use Sentry::Internal::CheckIn ();
use Sentry::Internal::CheckIn::MonitorConfig ();
use Sentry::Internal::Clock ();
use Sentry::Internal::Guard ();
use Sentry::Internal::Id::CheckIn ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Try qw(try_catch);
use Sentry::Scope ();

# Sentry::SDK->capture_check_in and ->monitor: warnings name its caller
our @CARP_NOT = qw(Sentry::SDK);

# Returns the id of the check-in, or undef if it was not sent. Invalid
# arguments are reported, not thrown: the job with a typo in its monitor
# configuration must still run.
# Spec: telemetry/check-ins/#capture-check-in
sub capture($class, $check_in, $monitor_config = undef) {
  return _invalid('capture_check_in takes a hash reference')
    if ref $check_in ne 'HASH';
  return _invalid('trace_id is set by the SDK') if exists $check_in->{trace_id};
  return _invalid('monitor_config is given twice')
    if exists $check_in->{monitor_config} && defined $monitor_config;
  return _capture(
    $check_in->%*,
    defined $monitor_config ? (monitor_config => $monitor_config) : (),
  );
}

# Runs $cb (a code reference) between check-ins in_progress and ok, or error if it dies or
# exits with an error status. Returns what $cb returns; what it dies with
# passes. Invalid arguments only cost the check-ins.
sub monitor($class, $monitor_slug, $cb, $monitor_config = undef) {
  my %check_in = (
    monitor_slug => $monitor_slug,
    check_in_id => Sentry::Internal::Id::CheckIn->generate->to_string,
  );
  my $id = _capture(
    %check_in,
    status => Sentry::Internal::CheckIn::IN_PROGRESS,
    defined $monitor_config ? (monitor_config => $monitor_config) : (),
  );

  my $started = Sentry::Internal::Clock::monotonic();
  my $ended = sub ($status) {
    _capture(
      %check_in,
      status => $status,
      duration => _microseconds(
        Sentry::Internal::Clock::monotonic() - $started,
      ),
    ) if defined $id;
  };
  return Sentry::Internal::Guard->call(
    $cb,
    sub ($failed, $) {
      $ended->(
        $failed
          ? Sentry::Internal::CheckIn::ERROR
          : Sentry::Internal::CheckIn::OK,
      );
    },
    sub (@) { $ended->(Sentry::Internal::CheckIn::OK) },
  );
}

sub _invalid($reason) {
  _warn("Not sending the check-in: $reason");
  return undef;
}

sub _warn($warning) {
  chomp(my $message = Carp::shortmess($warning =~ s/\n\z//r));
  logger->warn($message);
  return;
}

# A mistake in the monitor configuration costs only the mistaken part:
# without the check-in, Sentry would report the job as missed
sub _capture(%arguments) {
  my @problems;
  if (defined(my $given = $arguments{monitor_config})) {
    my $parsed = Sentry::Internal::CheckIn::MonitorConfig->parse($given);
    my $config =
      $arguments{monitor_config} = $parsed->is_ok ? $parsed->value : undef;
    @problems = $config ? $config->problems : $parsed->message;
  }

  # Outside of try_catch, which Carp skips, so would not name the caller
  my $invalid;
  my $check_in = try_catch(
    sub {
      Sentry::Internal::CheckIn->new(
        %arguments,
        trace_id => Sentry::Scope->trace_id,
      );
    },
    sub ($error) {
      $invalid = $error;
      undef;
    },
  );
  return _invalid($invalid) if defined $invalid;
  _warn($_) for @problems;
  return try_catch(
    sub {
      my (undef, $dynamic_sampling_context) = Sentry::Scope->trace_propagation;
      Sentry::Scope->get_client->capture_check_in(
        $check_in,
        $dynamic_sampling_context,
      );
    },
    sub ($error) {
      logger->error("Capturing the check-in failed: $error");
      return undef;
    },
  );
}

# Microseconds are more than Sentry shows; finer digits are floating point
# noise (0.30000000000000004)
sub _microseconds($seconds) {
  return 0 + sprintf '%.6f', $seconds;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Internal::CheckIn::Capture - Internal: check-ins of Sentry::SDK

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. What
L<Sentry::SDK/"capture_check_in"> and L<Sentry::SDK/"monitor"> do.

=cut
