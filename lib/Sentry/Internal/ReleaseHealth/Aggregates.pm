package Sentry::Internal::ReleaseHealth::Aggregates;
use Sentry::Internal::Base -base;

# Ended request sessions counted per release and environment (attrs),
# minute and user, see
# https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation.
# Used by the client's sessions buffer and by the sender process, which
# merges the counts of its worker; it loads no more than Sentry::Internal::Base.

# How long counts wait for more: the spec's periodic session flusher
use constant INTERVAL => 60;

# The outcomes an aggregate counts, see Sentry::Internal::ReleaseHealth::Session->outcome
use constant _OUTCOMES => qw(exited errored abnormal unhandled crashed);

# attributes key => {attrs, buckets}
has _groups => (is => 'rw', default => sub { {} });

sub is_empty($self) {
  return !$self->_groups->%*;
}

# Counts an ended Sentry::Internal::ReleaseHealth::Session of mode request
sub add_session($self, $session) {
  $self->_bucket(
    $session->attributes,
    $session->started_minute,
    $session->did,
  )->{$session->outcome}++;
  return $self;
}

# Adds the counts of the payload of a sessions item
sub add_payload($self, $payload) {
  for my $aggregate ($payload->{aggregates}->@*) {
    my $bucket = $self->_bucket(
      $payload->{attrs},
      $aggregate->@{qw(started did)},
    );
    $bucket->{$_} += $aggregate->{$_} for grep { $aggregate->{$_} } _OUTCOMES;
  }
  return $self;
}

sub _bucket($self, $attributes, $started, $did) {
  my $key = join "\0", map { "$_=$attributes->{$_}" } sort keys $attributes->%*;
  my $group = $self->_groups->{$key} //= { attrs => { $attributes->%* } };

  # A user's id is never empty, see Sentry::Internal::ReleaseHealth::Session->set_user
  return $group->{buckets}{join "\0", $started, $did // ''} //= {
    started => $started,
    defined $did ? (did => $did) : (),
  };
}

# The payloads of sessions items, one per release and environment
sub payloads($self) {
  my $groups = $self->_groups;
  return map { _payload($groups->{$_}) } sort keys $groups->%*;
}

sub _payload($group) {
  my ($attributes, $buckets) = $group->@{qw(attrs buckets)};
  return {
    attrs => $attributes,
    aggregates => [map { $buckets->{$_} } sort keys $buckets->%*],
  };
}

sub clear($self) {
  $self->_groups({});
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ReleaseHealth::Aggregates - Internal: counts of ended request sessions

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Counts
ended request sessions (C<add_session>) or the payloads of C<sessions>
items (C<add_payload>) per release, environment, minute and user, and
returns them as payloads of
L<session aggregates|https://develop.sentry.dev/sdk/telemetry/sessions/#session-aggregates-payload>
(C<payloads>). C<INTERVAL> is how long counts wait for more before they
are sent.

=cut
