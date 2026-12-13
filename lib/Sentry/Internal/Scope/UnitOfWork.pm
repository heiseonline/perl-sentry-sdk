package Sentry::Internal::Scope::UnitOfWork;
use Sentry::Internal::Base -base;

# What an isolation scope holds for its unit of work (e.g. a request): the
# request served, the release health session its errors count for, and
# what integrations keep for it. Clones of the scope share it, e.g. the
# threads of Coro working for one request; a unit of work begun in a scope
# (see Sentry::Scope->start_unit_of_work) is a new one, which starts with
# the data of the one before (a request's, for an isolation scope forked
# while serving it).

# Whether a unit of work began: the process's isolation scope holds the
# program's session in one that did not, unless it serves a request (CGI)
has is_started => (is => 'ro', default => false);

# The request being served (a Sentry::Instrumentation::Web::Request)
has request => (is => 'ro');

# A Sentry::Internal::ReleaseHealth::Session: of the program or the request
has session => (is => 'ro');

# Data of integrations and plugins for the unit of work, by package, e.g.
# the callbacks CGI::Application::Plugin::Sentry gets per request: the
# threads of Coro working for the request see them, too. Not part of
# events.
has integration_data => (is => 'lazy', default => sub { {} });

sub set_session($self, $session) {
  $self->{session} = $session;
  return $self;
}

# A unit of work begun in the one of this; %data (request, session)
# replaces what it starts with. Blessed, not checked by new: every request
# begins one, the fields are known.
sub begun($self, %data) {
  return bless {
    is_started => true,
    request => $self->{request},
    session => $self->{session},
    exists $self->{integration_data}
      ? (integration_data => { $self->{integration_data}->%* })
      : (),
    %data,
  }, ref $self;
}

# Of the scope events are captured with: the request and session of the
# last of the units of work (of the scopes in effect) that has one
sub merged($class, @units) {
  my ($request, $session);
  for my $unit (reverse @units) {
    $request //= $unit->{request};
    $session //= $unit->{session};
  }

  # Logs take it by the thousand: none if there is nothing. Blessed, not
  # checked by new: every event of a request merges one.
  return undef if !defined $request && !defined $session;
  return bless {
    is_started => false,
    request => $request,
    session => $session,
  }, $class;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Scope::UnitOfWork - Internal: the unit of work of an isolation scope

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice. The
request-scoped state of a L<Sentry::Scope>: the request, the release
health session and the data of integrations. Clones of a scope share it.

=head1 ATTRIBUTES

=head2 is_started

Whether a unit of work began, see L<Sentry::Scope/"start_unit_of_work">.
Failed outgoing requests, for example, are captured once per unit of
work, but each time outside of one.

=head2 request, session, integration_data

=head1 METHODS

=head2 set_session

=head2 begun

  my $unit = $unit->begun(request => $request);

A new unit of work, which starts with the request, session and a copy of
the integration data of this one, but for those given.

=head2 merged

  my $unit = Sentry::Internal::Scope::UnitOfWork->merged(@units);

The request and session of the last of the units that has one, C<undef>
if none has either.

=cut
