package Sentry::Integration::FCGI;
use Sentry::Base 'Sentry::Integration::Base';

use Scalar::Util                  qw(refaddr weaken);
use Sentry::Integration::Patcher  ();
use Sentry::Scope                 ();
use Sentry::Web::Request          qw(guarded);
use Sentry::Web::RequestData::Env ();

Sentry::Base::hide_from_carp(__PACKAGE__);

# The request being served per FCGI request object: its scopes, and those to
# restore when it ends
my %Serving;

# A FastCGI loop (FCGI directly, CGI::Fast, or anything built on FCGI)
# serves one request from Accept to Finish or the next Accept. Finish is
# when the client gets the end of the response, so that is when to send.
sub install ($self) {
  Sentry::Integration::Patcher::when_loaded(
    FCGI => sub {
      return if $self->is_disabled;

      my $problem = Sentry::Integration::Base::missing_api(
        ['FCGI', qw(Accept Finish GetEnvironment)]);
      return $self->disable($problem) if defined $problem;

      # Only starting a request depends on the client: a request started
      # ends, and leaves the scopes it set, whatever the client is by then
      Sentry::Integration::Patcher::around('FCGI', 'Accept', \&_accept,
        __PACKAGE__);
      Sentry::Integration::Patcher::around('FCGI', 'Finish', \&_finish,
        __PACKAGE__);
      $self->activate;
    }
  );
  return;
}

sub _accept ($orig, $fcgi, @args) {

  # Accept finishes the previous request; doing it first lets the client go
  # before the events are sent
  $fcgi->Finish if $Serving{ refaddr $fcgi };

  my $status = $orig->($fcgi, @args);
  guarded(sub { _start($fcgi) })
    if $status >= 0
    && !__PACKAGE__->is_disabled
    && Sentry::Scope->get_client->get_integration(__PACKAGE__);
  return $status;
}

sub _finish ($orig, $fcgi, @args) {
  my $state = delete $Serving{ refaddr $fcgi };
  guarded(sub { $state->{request}->finish }) if $state;

  my @result = $orig->($fcgi, @args);
  _leave($state) if $state;
  return wantarray ? @result : $result[0];
}

sub _leave ($state) {
  Sentry::Scope->set_scopes($state->{previous}->@*);
  guarded(sub { $state->{request}->release });
  return;
}

# A loop left without Finish (e.g. by last or exit) leaves its request
# unfinished. Finish lets the client go first; without the request object,
# its DESTROY ended the response. Whether this runs before or after the
# flush at exit (Sentry::SDK) does not matter: releasing the request sends.
# Children forked during a request inherit it, but do not serve it.
END {
  local $?;    ## no critic (Variables::RequireInitializationForLocalVars)
  for my $key (grep { $Serving{$_}{pid} == $$ } keys %Serving) {
    if (my $fcgi = $Serving{$key}{fcgi}) {
      guarded(sub { $fcgi->Finish });
      next;
    }
    my $state = delete $Serving{$key};
    guarded(sub { $state->{request}->finish });
    _leave($state);
  }
}

# Like mod_perl's phases, Accept and Finish are separate calls: no block can
# localize the scopes
sub _start ($fcgi) {
  my $data
    = Sentry::Web::RequestData::Env->new(environment => $fcgi->GetEnvironment);

  my @previous
    = Sentry::Scope->set_scopes(
      Sentry::Scope->get_isolation_scope->clone->request(undef),
      Sentry::Scope->get_current_scope->clone);
  my $state = $Serving{ refaddr $fcgi }
    = { previous => \@previous, fcgi => $fcgi, pid => $$ };
  weaken $state->{fcgi};

  $state->{request} = Sentry::Web::Request->begin(
    data   => $data,
    name   => ($data->method // 'GET') . ' ' . $data->path,
    source => 'url',
  );
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::FCGI - Requests of FastCGI processes

=head1 SYNOPSIS

  use CGI::Fast;
  use Sentry::SDK;

  Sentry::SDK->init({ dsn => '...', traces_sample_rate => 0.1 });

  while (my $q = CGI::Fast->new) {
    ...
  }

=head1 DESCRIPTION

A default integration, active once the application loads L<FCGI> (also
through L<CGI::Fast>). Every request a FastCGI loop accepts runs in its own
isolation and current scope and gets a transaction (op C<http.server>,
named after method and path with ids and tokens replaced by C<*>, source
C<url>). Applications instrumented on
their own, such as L<CGI::Application>, adopt it and give it their name
and HTTP status. Events captured during the request are sent once it is
finished, i.e. when the application calls C<Finish> or accepts the next
request: the client has the whole response by then. A loop left without
either finishes its last request when the process exits.

The request data of events contains method, URL, query string, headers and
cookies; the body only once an application instrumented on its own (such
as L<CGI::Application>) adopted the request.

Initialize the SDK before the loop. With a process manager forking the
workers (e.g. L<FCGI::ProcManager>), initialize it in the manager: the
children inherit the client, which is safe (see L<Sentry::SDK/"SENDING">).

=cut
