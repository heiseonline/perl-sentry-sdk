package Sentry::Session::Flusher;
use Sentry::Base -base;

use Sentry::Envelope::Item ();
use Sentry::Session        qw(REQUEST);
use Time::HiRes            ();

# Like sentry-python's SessionFlusher: ended sessions wait here until they
# are sent, those of requests as counts per minute and release. Without a
# thread, the client sends them when they are due at the end of a request,
# and whenever it flushes (also at exit).

use constant _FLUSH_INTERVAL => 60;

has interval       => _FLUSH_INTERVAL;
has _sessions      => sub { [] };        # payloads of application sessions
has _aggregates    => sub { {} };        # attributes key => {attrs, minutes}
has _pending_since => undef;
has _pid           => sub {$$};

sub add ($self, $session) {
  $self->_forget_parent;
  if ($session->mode eq REQUEST) {
    $self->_count($session);
  } else {
    push $self->_sessions->@*, $session->to_payload;
  }
  $self->_pending_since(Time::HiRes::time) if !defined $self->_pending_since;
  return $self;
}

sub _count ($self, $session) {
  my $attributes = $session->attributes;
  my $key   = join "\0", map {"$_=$attributes->{$_}"} sort keys $attributes->%*;
  my $group = $self->_aggregates->{$key} //= { attrs => $attributes };
  $group->{minutes}{ $session->started_minute }{ $session->outcome }++;
  return;
}

sub is_due ($self, $now = Time::HiRes::time) {
  my $since = $self->_pending_since;
  return defined $since && $now - $since >= $self->interval;
}

# The items of what is pending, which is forgotten: a session item per
# application session, a sessions item per release and environment
sub take_items ($self) {
  $self->_forget_parent;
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

  $self->_reset;
  return @items;
}

# A forked child sends only its own sessions
sub _forget_parent ($self) {
  return if $self->_pid == $$;
  $self->_reset;
  $self->_pid($$);
  return;
}

sub _reset ($self) {
  $self->_sessions([]);
  $self->_aggregates({});
  $self->_pending_since(undef);
  return $self;
}

1;

=encoding utf8

=head1 NAME

Sentry::Session::Flusher - Internal: ended sessions waiting to be sent

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. Keeps the
ended sessions of a client until it sends them: application sessions as
C<session> items, request sessions counted per minute, release and
environment as C<sessions> items (see
L<session aggregates|https://develop.sentry.dev/sdk/telemetry/sessions/#session-aggregates-payload>).

=cut
