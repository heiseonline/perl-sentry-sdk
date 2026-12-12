package Sentry::Integration::FCGI;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Scalar::Util                                   qw(blessed refaddr weaken);
use Sentry::Internal::AtExit                       ();
use Sentry::Instrumentation::Patcher               ();
use Sentry::Internal::Process                      ();
use Sentry::Internal::Runtime                      qw(FASTCGI);
use Sentry::Scope                                  ();
use Sentry::Scope::Context                         ();
use Sentry::Internal::Try                          qw(try_catch);
use Sentry::Instrumentation::Web::CGIHeader        ();
use Sentry::Instrumentation                        qw(guarded);
use Sentry::Instrumentation::Web::Request          qw(http_transaction_name);
use Sentry::Instrumentation::Web::RequestData::Env ();
use Sentry::Internal::TransactionSource            ();

Sentry::Internal::Base::hide_from_carp(__PACKAGE__);

# The request being served per FCGI request object: its scopes, and those to
# restore when it ends
my %Serving;

# A request accepted before the integration was installed (see
# _adopt_accepted), until Accept or Finish tells its request object
my $Adopted;

# The scopes as the SDK was initialized with output handles the integration
# cannot tell a request by (see _remember_scopes), until the next Accept or
# Finish
my $Before_init;

# Per output stream of a request (refaddr), until the end of its CGI
# header: the request's state
my %Reading_header;

Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__,
  sub {
    %Serving        = ();
    %Reading_header = ();
    undef $_ for $Adopted, $Before_init;
  }
);

# Of its root spans
sub origin ($self) {'auto.http.fcgi'}

# A FastCGI loop (FCGI directly, CGI::Fast, or anything built on FCGI)
# serves one request from Accept to Finish or the next Accept. Finish is
# when the client gets the end of the response, so that is when to send.
sub install ($self) {
  Sentry::Instrumentation::Patcher::when_loaded(
    FCGI => sub {
      return if $self->is_disabled;

      my $problem = Sentry::Integration::Base::missing_api(
        [
          'FCGI',
          qw(Accept Finish DESTROY GetEnvironment GetHandles IsFastCGI)
        ],
        ['FCGI::Stream', qw(PRINT WRITE)],
      );
      return $self->disable($problem) if defined $problem;

      # Only starting a request depends on the client: a request started
      # ends, and leaves the scopes it set, whatever the client is by then.
      # A request object dropped without Finish ends the response in its
      # DESTROY, which calls no Finish of Perl.
      Sentry::Instrumentation::Patcher::around('FCGI', 'Accept', \&_accept,
        __PACKAGE__);
      Sentry::Instrumentation::Patcher::around('FCGI', 'Finish', \&_finish,
        __PACKAGE__);
      Sentry::Instrumentation::Patcher::around('FCGI', 'DESTROY', \&_destroy,
        __PACKAGE__);

      # Every print of the response passes here: no message relocation,
      # whose cost would be paid per print
      for my $output ([PRINT => \&_print], [WRITE => \&_write]) {
        Sentry::Instrumentation::Patcher::around('FCGI::Stream', $output->@*,
          __PACKAGE__, relocate_messages => 0);
      }
      $self->activate;

      # Also the manager of a process pool (e.g. FCGI::ProcManager), which
      # serves no request itself
      Sentry::Internal::Runtime->runs_web_application;
      guarded(\&_adopt_accepted);
    }
  );
  return;
}

sub _accept ($orig, $fcgi, @args) {
  guarded(sub { _undo_unseen_request($fcgi) }) if $Before_init;

  # Accept finishes the previous request; doing it first lets the client go
  # before the events are sent
  $fcgi->Finish if _serving($fcgi) || _adopted();

  my $status = $orig->($fcgi, @args);
  guarded(sub { _start($fcgi) })
    if $status >= 0
    && !__PACKAGE__->is_disabled
    && Sentry::Scope->get_client->get_integration(__PACKAGE__);
  return $status;
}

sub _finish ($orig, $fcgi, @args) {
  guarded(sub { _undo_unseen_request($fcgi) }) if $Before_init;
  return _ending(_take_serving($fcgi) // _take_adopted(), $orig, $fcgi, @args);
}

# Unlike Finish, of any object: the adopted request is not necessarily its.
sub _destroy ($orig, $fcgi, @args) {
  my $state = _take_serving($fcgi) // return $orig->($fcgi, @args);
  return _ending($state, $orig, $fcgi, @args);
}

# The state of the request the object serves in this process. Children
# forked during a request inherit it, but its end is the parent's.
sub _serving ($fcgi) {
  my $state = $Serving{ refaddr $fcgi };
  return $state
    && Sentry::Internal::Process->owns($state->{owner}) ? $state : undef;
}

sub _take_serving ($fcgi) {
  my $state = _serving($fcgi) // return undef;
  delete $Serving{ refaddr $fcgi };
  return $state;
}

sub _ending ($state, $orig, @args) {
  _end($state) if $state;

  my @result = $orig->(@args);
  _leave($state) if $state;
  return wantarray ? @result : $result[0];
}

sub _end ($state) {
  delete $Reading_header{ $state->{stdout} } if $state->{stdout};
  my $request = $state->{request} // return;
  guarded(sub { $request->finish });
  return;
}

# An adopted request may have been started in the block of an application
# (CGI::Application's run), which restored the scopes when it ended: then
# the token restores nothing
sub _leave ($state) {
  $state->{token}->restore;
  my $request = $state->{request} // return;
  guarded(sub { $request->release });
  return;
}

# FastCGI servers do not tell the application the HTTP status of its
# response: it is in the CGI header the application prints, e.g. a Status
# header of its own
sub _print ($orig, $stream, @output) {
  _read_header($stream, join $, // '', @output) if %Reading_header;
  return $orig->($stream, @output);
}

sub _write ($orig, $stream, @args) {
  my ($buffer, $length, $offset) = @args;
  _read_header($stream, substr $buffer, $offset // 0, $length // length $buffer)
    if %Reading_header;
  return $orig->($stream, @args);
}

sub _read_header ($stream, $output) {
  my $state = $Reading_header{ refaddr $stream } // return;
  guarded(sub {
    return if !$state->{header}->add_output($output);
    delete $Reading_header{ refaddr $stream };
  });
  return;
}

# A loop left without Finish (e.g. by last or exit) leaves its request
# unfinished. Finish lets the client go first; without the request object,
# its DESTROY ended the response. Before the flush at exit: the
# root span is sent with the rest. Children forked during a request
# inherit it, but do not serve it.
Sentry::Internal::AtExit->register(
  Sentry::Internal::AtExit::END_REQUESTS,
  __PACKAGE__,
  sub {
    for my $key (grep { Sentry::Internal::Process->owns($Serving{$_}{owner}) }
      keys %Serving) {
      if (my $fcgi = $Serving{$key}{fcgi}) {
        guarded(sub { $fcgi->Finish });
        next;
      }
      my $state = delete $Serving{$key};
      _end($state);
      _leave($state);
    }
    if (my $state = _take_adopted()) {
      _end($state);
      _leave($state);
    }
  }
);

# Like mod_perl's phases, Accept and Finish are separate calls: no block can
# localize the scopes
sub _start ($fcgi) {
  # Run as CGI script, the process is the request: the CGI integration's
  return if !$fcgi->IsFastCGI && Sentry::Instrumentation::Web::Request->current;

  my (undef, $stdout) = $fcgi->GetHandles;
  my $state = $Serving{ refaddr $fcgi }
    = _begin($fcgi->GetEnvironment, $stdout);
  $state->{fcgi} = $fcgi;
  weaken $state->{fcgi};
  return;
}

# The SDK initialized during a request, e.g. by
# CGI::Application::Plugin::Sentry in the first request of the process,
# when the loop had accepted it already: the request is served like the
# following ones, with sending held until it is finished. FCGI ties the
# output handle while it serves a request; that of CGI::Fast and of
# FCGI::Request's defaults is STDOUT, their environment %ENV. A request
# with an environment of its own (%ENV is the process's, without
# REQUEST_METHOD) cannot be traced, but gets scopes of its own all the
# same: what it sets must not stick to the process's, which the following
# requests start from.
sub _adopt_accepted () {
  my $stream = tied *STDOUT;
  return _remember_scopes()
    if !blessed $stream || !$stream->isa('FCGI::Stream');
  return if _adopted() || Sentry::Instrumentation::Web::Request->current;

  $Adopted
    = exists $ENV{REQUEST_METHOD}
    ? _begin(\%ENV, \*STDOUT)
    : { token => _enter_own_scopes(), owner => Sentry::Internal::Process->id };
  return;
}

# A loop with output handles of its own (FCGI::Request(\*IN, \*OUT, ...))
# may have accepted a request already, which nothing tells until the loop
# uses the request object again. If its environment is a request's by then,
# what that request set in the process's scopes (e.g. the user) is undone
# before the next one starts from them.
sub _remember_scopes () {
  return if Sentry::Instrumentation::Web::Request->current;
  my $context = Sentry::Scope::Context->active;
  $Before_init = {
    owner     => Sentry::Internal::Process->id,
    isolation => refaddr $context->isolation,
    context   => $context->clone,
  };
  return;
}

sub _undo_unseen_request ($fcgi) {
  my $before = $Before_init;
  undef $Before_init;
  return
    if !Sentry::Internal::Process->owns($before->{owner})
    || refaddr(Sentry::Scope->get_isolation_scope) != $before->{isolation};

  # Run as CGI, %ENV is the one request's from the start
  return if !$fcgi->IsFastCGI;

  my $environment = $fcgi->GetEnvironment;
  Sentry::Scope::Context->replace($before->{context})
    if ref $environment eq 'HASH' && exists $environment->{REQUEST_METHOD};
  return;
}

# That of a parent process is not this one's to serve
sub _adopted () {
  undef $Adopted
    if $Adopted && !Sentry::Internal::Process->owns($Adopted->{owner});
  return $Adopted;
}

sub _take_adopted () {
  my $state = _adopted();
  undef $Adopted;
  return $state;
}

# Returns the token restoring the scopes before
sub _enter_own_scopes () {
  my $context = Sentry::Scope::Context->active->clone;
  $context->isolation->request(undef);
  return Sentry::Scope::Context->enter($context);
}

# Without a request to end, nothing would restore the scopes before: the
# request goes on in the process's, as without the integration
sub _begin ($environment, $stdout) {
  my $state
    = { token => _enter_own_scopes(), owner => Sentry::Internal::Process->id };
  return try_catch(
    sub { _begin_request($state, $environment, $stdout) },
    sub ($error) {
      delete $Reading_header{ $state->{stdout} } if $state->{stdout};
      $state->{token}->restore;
      die $error;
    }
  );
}

sub _begin_request ($state, $environment, $stdout) {
  my $data = Sentry::Instrumentation::Web::RequestData::Env->new(
    environment => $environment);

  if (my $stream = tied *$stdout) {
    $state->{stdout} = refaddr $stream;
    $state->{header} = Sentry::Instrumentation::Web::CGIHeader->new;
    $Reading_header{ $state->{stdout} } = $state;
  }

  Sentry::Internal::Runtime->serves_requests(FASTCGI);
  $state->{request} = Sentry::Instrumentation::Web::Request->begin(
    data            => $data,
    name            => http_transaction_name($data->method, $data->path),
    source          => Sentry::Internal::TransactionSource::URL,
    origin          => __PACKAGE__->origin,
    response_header => $state->{header},
  );
  return $state;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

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
isolation and current scope and gets a root span (op C<http.server>,
named after method and path with ids and tokens replaced by C<*>, source
C<url>) that ends with the HTTP status of the CGI header the application
prints (its C<Status> header or non-parsed status line, 302 for a
C<Location> of another site, else 200; none for a C<Location> of the same
site, which depends on the server) as attribute
C<http.response.status_code>, status C<error> from 400 on. Applications
instrumented on their own, such as L<CGI::Application>, adopt it and give
it their name. Events captured during the request, the request's span and
its child spans are sent once it is finished, i.e. when the application
calls C<Finish>, accepts the next request or drops the request object: the
client has the whole response by then, and nothing of the request waits
for a later one. A loop left without either finishes its last request when the
process exits.

The SDK may also be initialized during a request, as
L<CGI::Application::Plugin::Sentry> does in the first one of a process:
that request is served the same way if its output handle is C<STDOUT> and
its environment C<%ENV>, the defaults of L<CGI::Fast> and L<FCGI>. With an
environment of its own, it is not traced, but still gets scopes of its own,
so that what it sets (e.g. the user) does not stick to the following
requests. With other output handles, nothing tells that request while it
lasts: its events are sent at once, it gets no span, and what it set
in the scopes is undone before the next request. Initialize the SDK before
the loop.

The request data of events contains method, URL, query string, headers and
cookies; the body only once an application instrumented on its own (such
as L<CGI::Application>) adopted the request.

Initialize the SDK before the loop. With a process manager forking the
workers (e.g. L<FCGI::ProcManager>), initialize it in the manager: the
children inherit the client, which is safe (see L<Sentry::SDK/"SENDING">).

L<FCGI> ties C<STDIN> to the request, so it has no file descriptor a
child process could inherit: L<IPC::Cmd>'s C<run> dies on it, after
warning C<Could not dup 'STDIN'>, with or without the SDK. Give the child
another C<STDIN>:

  local *STDIN;
  open STDIN, '<', '/dev/null' or die "/dev/null: $!\n";
  my ($ok, $error) = IPC::Cmd::run(command => ['gzip', '-k', $file]);

=cut
