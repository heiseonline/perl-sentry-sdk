package Sentry::Envelope;
use Mojo::Base -base, -signatures;

use Mojo::JSON qw(encode_json);
use POSIX      qw(strftime);
use Readonly   qw(Readonly);
use Sentry::Envelope::Item;
use Time::HiRes;

Readonly my $MILLISECONDS_PER_SECOND => 1000;

# https://develop.sentry.dev/sdk/data-model/envelopes/

has headers => sub { {} };
has items   => sub { [] };

sub for_event ($package, $event, $dsn) {
  my $type = ($event->{type} // '') eq 'transaction' ? 'transaction' : 'event';
  my $sdk  = $event->{sdk} // {};

  my %headers = (event_id => $event->{event_id}, dsn => $dsn->to_public_string);
  $headers{sdk} = { name => $sdk->{name}, version => "$sdk->{version}" }
    if $sdk->{name} && defined $sdk->{version};
  if (my $trace = _dynamic_sampling_context($event, $dsn)) {
    $headers{trace} = $trace;
  }

  return $package->new(headers => \%headers)
    ->add_item(Sentry::Envelope::Item->new(type => $type, payload => $event));
}

# https://develop.sentry.dev/sdk/telemetry/traces/dynamic-sampling-context/
sub _dynamic_sampling_context ($event, $dsn) {
  my $trace_id = (($event->{contexts} // {})->{trace} // {})->{trace_id}
    or return undef;
  my $is_transaction = ($event->{type} // '') eq 'transaction';
  my $sample_rate    = ($event->{tags} // {})->{__sentry_sampleRate};

  my %context = (
    trace_id    => $trace_id,
    public_key  => $dsn->user,
    release     => $event->{release},
    environment => $event->{environment},
    transaction => $event->{transaction},

    # Unsampled transactions are never sent
    $is_transaction      ? (sampled     => 'true')         : (),
    defined $sample_rate ? (sample_rate => "$sample_rate") : (),
  );

  return { map { defined $context{$_} ? ($_ => $context{$_}) : () }
      keys %context };
}

sub add_item ($self, $item) {
  push $self->items->@*, $item;
  return $self;
}

# Removes the items $predicate returns true for and returns them
sub remove_items ($self, $predicate) {
  my (@kept, @removed);
  push @{ $predicate->($_) ? \@removed : \@kept }, $_ for $self->items->@*;
  $self->items(\@kept);
  return @removed;
}

# sent_at is the time of sending, so that Sentry can correct clock drift
sub serialize ($self) {
  my $headers = { $self->headers->%*, sent_at => _rfc3339(Time::HiRes::time) };
  return join "\n", encode_json($headers),
    map { $_->serialize } $self->items->@*;
}

sub _rfc3339 ($epoch) {
  my $milliseconds = int(($epoch - int $epoch) * $MILLISECONDS_PER_SECOND);
  return strftime('%Y-%m-%dT%H:%M:%S', gmtime $epoch)
    . sprintf('.%03dZ', $milliseconds);
}

1;
