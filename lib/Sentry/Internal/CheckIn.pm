package Sentry::Internal::CheckIn;
use Sentry::Internal::Base -base;

use Exporter                      qw(import);
use List::Util                    qw(any);
use Scalar::Util                  qw(blessed);
use Sentry::Envelope::Item        ();
use Sentry::Internal::Id::CheckIn ();
use Sentry::Internal::Util        qw(is_finite_number);

# https://develop.sentry.dev/sdk/telemetry/check-ins/

use constant { IN_PROGRESS => 'in_progress', OK => 'ok', ERROR => 'error', };

our @EXPORT_OK = qw(IN_PROGRESS OK ERROR);

use constant _STATUSES => (IN_PROGRESS, OK, ERROR);

# Without location: Sentry::SDK names its caller
sub _invalid ($reason) {
  die "$reason\n";
}

has check_in_id    => undef;
has monitor_slug   => undef;
has status         => undef;
has duration       => undef;    # seconds
has monitor_config => undef;    # a Sentry::Internal::CheckIn::MonitorConfig
has trace_id       => undef;

# Dies with the reason if the arguments do not make a check-in Sentry
# accepts: Sentry::SDK warns, so mistakes show up at the first run, not as
# missing check-ins. Unknown ones first, see _reject_unknown_arguments.
# %args: monitor_slug, status, check_in_id (default: a new one), duration,
# monitor_config, trace_id.
sub new ($class, %args) {
  my $self = $class->SUPER::new(%args);
  my $slug = $self->monitor_slug;
  _invalid 'A check-in needs a monitor_slug'
    if !defined $slug || ref $slug || !length $slug;

  my $status = $self->status // '';
  _invalid "Invalid check-in status '$status': one of " . join ', ', _STATUSES
    if !any { $status eq $_ } _STATUSES;

  my $given = $self->check_in_id;
  my $id
    = defined $given
    ? Sentry::Internal::Id::CheckIn->parse($given)
    : Sentry::Internal::Id::CheckIn->generate;
  _invalid "Invalid check_in_id '$given': not a UUID" if !$id;
  $self->check_in_id($id->to_string);

  my $duration = $self->duration;
  _invalid 'The duration of a check-in is a number of seconds'
    if defined $duration && !_is_non_negative($duration);
  $self->duration(0+ $duration) if defined $duration;

  my $config = $self->monitor_config;
  _invalid 'monitor_config is a Sentry::Internal::CheckIn::MonitorConfig'
    if defined $config
    && !(blessed $config
      && $config->isa('Sentry::Internal::CheckIn::MonitorConfig'));
  return $self;
}

sub _reject_unknown_arguments ($self, @unknown) {    ## no critic (Subroutines::ProhibitUnusedPrivateSubroutines)
  _invalid "Unknown check-in arguments: @unknown";
}

sub _is_non_negative ($value) {
  return is_finite_number($value) && $value >= 0;
}

# The check_in item; release and environment are the client's
sub to_payload ($self, %client) {
  my %payload = (
    check_in_id  => $self->check_in_id,
    monitor_slug => "${\ $self->monitor_slug }",
    status       => $self->status,
  );
  $payload{duration} = $self->duration if defined $self->duration;
  $payload{$_} = $client{$_}
    for grep { defined $client{$_} } qw(release environment);
  $payload{monitor_config} = $self->monitor_config->to_payload
    if $self->monitor_config;
  $payload{contexts} = { trace => { trace_id => $self->trace_id } }
    if defined $self->trace_id;
  return \%payload;
}

sub to_envelope_item ($self, %client) {
  return Sentry::Envelope::Item->new(
    type    => 'check_in',
    payload => $self->to_payload(%client),
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::CheckIn - Internal: a check-in of a cron monitor

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<check-in|https://develop.sentry.dev/sdk/telemetry/check-ins/>,
validated when created. See L<Sentry::SDK/"CRON MONITORING">.

=cut
