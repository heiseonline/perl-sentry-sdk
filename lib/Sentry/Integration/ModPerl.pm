package Sentry::Integration::ModPerl;
use Sentry::Base 'Sentry::Integration::Base';

use Sentry::Scope                     ();
use Sentry::Try                       qw(try_catch);
use Sentry::Web::Request              qw(guarded);
use Sentry::Web::RequestData::ModPerl ();

use constant _HTTP_INTERNAL_SERVER_ERROR => 500;
use constant _MECHANISM => { type => 'auto.http.mod_perl', handled => 0 };

# The modules of mod_perl's API the integration calls; part of mod_perl,
# loaded only when running under it
use constant _API_MODULES => qw(
  Apache2::Const Apache2::ServerUtil Apache2::RequestRec Apache2::RequestUtil
  Apache2::Connection Apache2::URI APR::Table
);

sub _under_mod_perl2 () {
  return ($ENV{MOD_PERL_API_VERSION} // 0) == 2
    || ($ENV{MOD_PERL} // '') =~ m{\Amod_perl/2\b};
}

# Every request of the server gets its own scopes and transaction, whatever
# handles it (ModPerl::Registry or PerlRun scripts, handlers of any kind),
# without changes to the application: Sentry::SDK->init in the startup file
# is enough. A phase handler on the server starts the request as early as
# possible, a cleanup handler ends it after the response has been sent.
sub setup_once ($self, $add_global_event_processor) {
  return if !_under_mod_perl2();

  my $problem = _load_api();
  return $self->disable($problem) if defined $problem;

  Apache2::ServerUtil->server->push_handlers(
    PerlPostReadRequestHandler => \&_post_read_request);
  return;
}

sub _load_api () {
  for my $module (_API_MODULES) {
    my $loaded = try_catch(sub { require(($module =~ s{::}{/}gr) . '.pm'); 1 },
      sub ($error) {undef});
    return "cannot load $module" if !$loaded;
  }
  Apache2::Const->import(-compile => qw(OK DECLINED));

  return Sentry::Integration::Base::missing_api(
    ['Apache2::ServerUtil', qw(server)],
    [
      'Apache2::RequestRec',
      qw(method unparsed_uri args headers_in status connection notes
        construct_url pnotes push_handlers is_initial_req)
    ],
    ['Apache2::Connection', qw(aborted)],
    ['APR::Table',          qw(get do)],
  );
}

sub _post_read_request ($r) {
  guarded(sub { _start($r) })
    if $r->is_initial_req
    && Sentry::Scope->get_client->get_integration(__PACKAGE__)
    && !__PACKAGE__->is_disabled;
  return Apache2::Const::DECLINED();
}

# The phases of a request are separate calls, so no block can localize the
# scopes: they are set here and restored in the cleanup handler, which
# Apache runs however the request ends.
sub _start ($r) {
  my $state = {};
  $r->pnotes(__PACKAGE__, $state);
  $r->push_handlers(PerlCleanupHandler => \&_cleanup);

  # Only once the cleanup handler is sure to restore them
  my $isolation = Sentry::Scope->get_isolation_scope->clone->request(undef);
  $state->{previous} = [
    Sentry::Scope->set_scopes(
      $isolation, Sentry::Scope->get_current_scope->clone
    )
  ];

  my $data = $state->{data} = Sentry::Web::RequestData::ModPerl->new(r => $r);
  $state->{request} = Sentry::Web::Request->begin(
    data   => $data,
    name   => $r->method . ' ' . (split /\?/, $r->unparsed_uri // '/')[0],
    source => 'url',
  );
  return;
}

sub _cleanup ($r) {
  my $state   = $r->pnotes(__PACKAGE__) or return Apache2::Const::OK();
  my $request = $state->{request};

  guarded(sub { _finish($r, $request) })            if $request;
  $state->{data}->detach                            if $state->{data};
  Sentry::Scope->set_scopes($state->{previous}->@*) if $state->{previous};
  $r->pnotes(__PACKAGE__, undef);

  # The response is complete: sending no longer delays the client
  guarded(sub { $request->release }) if $request;
  return Apache2::Const::OK();
}

sub _finish ($r, $request) {
  my $status = $r->status;

  if ($r->connection->aborted) {
    Sentry::Scope->get_isolation_scope->add_breadcrumb({
      category => 'http',
      level    => 'info',
      message  => 'The client closed the connection',
    });
    $request->cancel;
  } elsif ($status >= _HTTP_INTERNAL_SERVER_ERROR && !$request->failed) {
    _capture_handler_error($r, $request);
  }

  $request->finish($status);
  return;
}

# mod_perl and ModPerl::Registry log the exception a handler died with and
# keep its message in the notes; the exception itself is gone. Applications
# instrumented on their own (e.g. CGI::Application) failed the request.
sub _capture_handler_error ($r, $request) {
  my $error = $r->notes->get('error-notes') // return;

  # ModPerl::Registry leaves a comma behind its message
  $error =~ s/,\s*\z//;
  return if !length $error;

  Sentry::Scope->get_current_scope->capture_exception($error,
    { mechanism => { _MECHANISM->%* } });
  $request->fail;
  return;
}

1;

=encoding utf8

=head1 NAME

Sentry::Integration::ModPerl - Requests of a mod_perl 2 server

=head1 SYNOPSIS

  # httpd.conf
  PerlPostConfigRequire /path/to/startup.pl

  # startup.pl
  use Sentry::SDK;
  Sentry::SDK->init({ dsn => '...', traces_sample_rate => 0.1 });

=head1 DESCRIPTION

A default integration, active when the process runs under mod_perl 2.
Initialized in the startup file, every request of the server runs in its
own isolation and current scope and gets a transaction (op
C<http.server>), whatever handles it: L<ModPerl::Registry> or
L<ModPerl::PerlRun> scripts, response handlers of any kind. Applications
need no changes. Applications instrumented on their own, such as
L<CGI::Application> (see L<Sentry::Integration::CGIApplication>), adopt
the request: the transaction is renamed after their run mode.

The transaction is named after method and path (C<GET /perl/hello.pl>,
source C<url>) and ends with the HTTP status of the response. If the
client closed the connection before the response was complete, it ends
with C<cancelled> and a breadcrumb says so. If a handler died (status 500
and an C<error-notes> note, as mod_perl and L<ModPerl::Registry> leave
them), its message is captured as unhandled exception (mechanism
C<auto.http.mod_perl>), unless the application captured the error itself.

Events captured during the request are held back and sent in the cleanup
phase, after the response has been sent. The request data of events
contains method, URL, query string, headers and cookies (see
L<Sentry::DataScrubber>); the body only once an application instrumented
on its own (such as L<CGI::Application>) adopted the request.

=head2 Setup

C<Sentry::SDK-E<gt>init> pushes a C<PerlPostReadRequestHandler> on the
main server; it starts the request and pushes a C<PerlCleanupHandler> that
ends it. Initialize the SDK in the startup file, i.e. in the parent
process: the children forked from it inherit the client, which is safe
(see L<Sentry::SDK/"SENDING">). Initialized later in a child, only that
child's following requests are traced.

Virtual hosts that set a C<PerlPostReadRequestHandler> of their own
replace the one of the main server unless they set
C<PerlOptions +MergeHandlers>.

Only the prefork MPM is supported: the scopes in effect are process-wide
while a request is served.

=cut
