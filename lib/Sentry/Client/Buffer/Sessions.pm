package Sentry::Client::Buffer::Sessions;
use Sentry::Base 'Sentry::Client::Buffer';

use Sentry::Envelope::Item ();
use Sentry::Session        qw(REQUEST);

# Like sentry-python's SessionFlusher: ended sessions wait here until they
# are sent, those of requests as counts per minute and release, at most a
# minute. Sent at the end of a request only when due: counting requests is
# what the waiting is for.

has interval             => 60;
has sends_at_request_end => !!0;

has _sessions   => sub { [] };    # payloads of application sessions
has _aggregates => sub { {} };    # attributes key => {attrs, minutes}

sub keep ($self, $session) {
  if ($session->mode eq REQUEST) {
    $self->_count_request($session);
  } else {
    push $self->_sessions->@*, $session->to_payload;
  }
  return;
}

sub _count_request ($self, $session) {
  my $attributes = $session->attributes;
  my $key   = join "\0", map {"$_=$attributes->{$_}"} sort keys $attributes->%*;
  my $group = $self->_aggregates->{$key} //= { attrs => $attributes };
  $group->{minutes}{ $session->started_minute }{ $session->outcome }++;
  return;
}

# A session item per application session, a sessions item per release and
# environment
sub envelope_items ($self) {
  my @items
    = map { Sentry::Envelope::Item->new(type => 'session', payload => $_) }
    $self->_sessions->@*;

  my $aggregates = $self->_aggregates;
  for my $key (sort keys $aggregates->%*) {
    my ($attributes, $minutes) = $aggregates->{$key}->@{qw(attrs minutes)};
    push @items,
      Sentry::Envelope::Item->new(
        type    => 'sessions',
        payload => {
          attrs      => $attributes,
          aggregates => [
          map { +{ started => $_, $minutes->{$_}->%* } }
          sort keys $minutes->%*
          ],
        }
      );
  }
  return @items;
}

sub forget ($self) {
  $self->_sessions([]);
  $self->_aggregates({});
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Client::Buffer::Sessions - Internal: ended sessions waiting to be sent

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. A
L<Sentry::Client::Buffer> keeping the ended sessions of a client:
application sessions as C<session> items, request sessions counted per
minute, release and environment as C<sessions> items (see
L<session aggregates|https://develop.sentry.dev/sdk/telemetry/sessions/#session-aggregates-payload>).

=cut
