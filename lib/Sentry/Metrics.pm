package Sentry::Metrics;
use Sentry::Internal::Base -base;

use Scalar::Util             qw(blessed);
use Sentry::Internal::Logger qw(logger);
use Sentry::Scope            ();
use Sentry::Internal::Try    qw(try_catch);
use Sentry::Internal::Value  qw(described is_finite_number);

# https://develop.sentry.dev/sdk/telemetry/metrics/
# Like sentry_sdk.metrics: the trace-connected metrics, not the statsd
# metrics Sentry has dropped

use constant _OPTIONS => qw(attributes scope timestamp unit);

sub count ($self, $name = undef, $value = 1, @args) {
  return _capture(counter => $name, $value, @args);
}

sub gauge ($self, @args) {
  return _capture(gauge => @args);
}

sub distribution ($self, @args) {
  return _capture(distribution => @args);
}

# Wrong arguments are reported (see Sentry::Client->capture_metric),
# recording a metric must not die
sub _capture ($type, $name = undef, $value = undef, $options = {}, @extra) {
  # Sending a full batch must not change them
  local ($!, $?);    ## no critic (Variables::RequireInitializationForLocalVars)
  logger->warn("Sentry::Metrics: ignoring @{[ scalar @extra ]} extra arguments")
    if @extra;
  if (ref $options ne 'HASH') {
    logger->warn("Sentry::Metrics: ignoring options '$options', no hash");
    $options = {};
  }
  my %options = $options->%*;
  my %known   = map { ($_ => 1) } _OPTIONS;
  if (my @unknown = sort grep { !$known{$_} } keys %options) {
    logger->warn("Sentry::Metrics: ignoring unknown options @unknown");
    delete @options{@unknown};
  }

  my $scope = delete $options{scope};
  if (defined $scope && !(blessed $scope && $scope->isa('Sentry::Scope'))) {
    logger->warn("Sentry::Metrics: ignoring scope '$scope', no Sentry::Scope");
    undef $scope;
  }

  if (exists $options{timestamp}) {
    my $timestamp = delete $options{timestamp};
    my $epoch     = _epoch_of($timestamp);
    if (defined $epoch) {
      $options{timestamp} = $epoch;
    } elsif (defined $timestamp) {
      logger->warn('Sentry::Metrics: ignoring timestamp '
          . described($timestamp)
          . ', neither epoch seconds nor a date and time object');
    }
  }

  logger->log("[$type] @{[ $name // '' ]}: @{[ $value // '' ]}", __PACKAGE__);
  ($scope // Sentry::Scope->get_current_scope)
    ->capture_metric(
      { %options, type => $type, name => $name, value => $value });
  return;
}

# https://develop.sentry.dev/sdk/telemetry/metrics/#metrics-module: the
# language's date and time type, epoch seconds without one. Perl has none
# of its own; DateTime has hires_epoch, Time::Piece and Time::Moment have
# epoch.
sub _epoch_of ($timestamp) {
  my $method
    = !blessed $timestamp            ? undef
    : $timestamp->can('hires_epoch') ? 'hires_epoch'
    : $timestamp->can('epoch')       ? 'epoch'
    :                                  return undef;

  # A class of its own may die, recording a metric must not
  my $epoch
    = defined $method
    ? try_catch(sub { scalar $timestamp->$method }, sub (@) {undef})
    : $timestamp;
  return is_finite_number($epoch) && $epoch >= 0 ? 0+ $epoch : undef;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Metrics - Sends metrics to Sentry

=head1 SYNOPSIS

  my $metrics = Sentry::SDK->metrics;

  $metrics->count('checkout.completed');
  $metrics->count('email.sent', 3, { attributes => { template => 'welcome' } });
  $metrics->gauge('queue.length', $queue->size);
  $metrics->distribution('cart.value', 42.5,
    { unit => 'euro', attributes => { 'payment.method' => 'card' } });

=head1 DESCRIPTION

Sends L<metrics|https://develop.sentry.dev/sdk/telemetry/metrics/> to
Sentry: counters, gauges and distributions, each value linked to the trace
(and the span, while one is active) it was recorded in, as L<the metrics
spec|https://develop.sentry.dev/sdk/telemetry/metrics/#tracing-association>
asks. Sentry aggregates them; the SDK sends every value.
L<Sentry::SDK/"metrics"> returns the object.

Every call sends a metric value. To filter or change them, use
L<Sentry::SDK/"before_send_metric">. Metrics are sent in batches, see
L<Sentry::SDK/METRICS>, with the attributes logs have (see
L<Sentry::Logs>) and C<sentry.timestamp.sequence>, which orders values of
the same time. Values that are no finite number are dropped with a warning.

Keep the attributes few and their values from a small set (no ids):
Sentry aggregates by every combination of them.

=head1 METHODS

=head2 count

  $metrics->count($name, $value, \%options);

Adds C<$value> (default 1) to the counter C<$name>.

=head2 gauge

  $metrics->gauge($name, $value, \%options);

Sets the gauge C<$name> to C<$value>.

=head2 distribution

  $metrics->distribution($name, $value, \%options);

Records C<$value> in the distribution C<$name>, e.g. a duration.

=head2 Options

=over

=item unit

The unit of the value, e.g. C<millisecond>, C<byte> or C<percent>; any text.
L<Sentry::Unit> has constants of the units Sentry supports.

=item attributes

A hash of attributes, as for L<Sentry::Logs>.

=item scope

The L<Sentry::Scope> to capture the value with, as current scope: its
attributes and trace apply. Default: the current scope.

=item timestamp

When the value was recorded: seconds since the epoch, or an object of
L<DateTime>, L<Time::Piece>, L<Time::Moment> or another class with an
C<epoch> method. Default, and with a warning for anything else: now.

=back

Names are best dot-separated, e.g. C<http.request.duration>. All methods
return nothing.

=head1 SEE ALSO

L<Sentry::SDK/"metrics">, L<Sentry::Logs>

=cut
