package Sentry::Integration::ModPerl;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use List::Util qw(any);
use Sentry::Internal::HttpStatus qw(FIRST_SERVER_ERROR);
use Sentry::Internal::Integration ();
use Sentry::Internal::Logger qw(logger);
use Sentry::Internal::Runtime qw(MOD_PERL);
use Sentry::Scope ();
use Sentry::Scope::Context ();
use Sentry::Internal::ReportedExceptions ();
use Sentry::Internal::Unhandled ();
use Sentry::Internal::Stacktrace::Registry ();
use Sentry::Result ();
use Sentry::Internal::Try qw(try_catch);
use Sentry::Instrumentation qw(guarded guarded_callback);
use Sentry::Instrumentation::Web::Request qw(http_transaction_name);
use Sentry::Instrumentation::Web::RequestData::ModPerl ();
use Sentry::Internal::TransactionSource ();
use Sentry::Severity ();

use constant _AMBIGUOUS_INTERPRETER =>
  'Sentry::Integration::ModPerl does not know which servers this Perl' .
  ' interpreter serves, as virtual hosts have PerlOptions +Parent: add' .
  ' "PerlPostReadRequestHandler Sentry::Integration::ModPerl" to them, or' .
  ' initialize the SDK in a <Perl> section';
# The handlers of SetHandler running Perl code as response handler
use constant _PERL_HANDLERS => { 'perl-script' => true, modperl => true };
# The modules of mod_perl's API the integration calls; part of mod_perl,
# loaded only when running under it
use constant _API_MODULES => qw(
  Apache2::Const Apache2::ServerUtil Apache2::RequestRec Apache2::RequestUtil
  Apache2::Connection Apache2::URI Apache2::ServerRec Apache2::MPM
  Apache2::PerlSections APR::Table APR::Pool
);

# A SENTRY_DSN set for the server only reaches Perl through PerlPassEnv or
# PerlSetEnv; without, init would silently send nothing
sub missing_dsn_hint($self) {
  return undef if !Sentry::Internal::Runtime->is_mod_perl2;
  return (
    'mod_perl hides the environment from Perl, pass SENTRY_DSN with' .
    ' "PerlPassEnv SENTRY_DSN"'
  );
}

# Of its root spans and the exceptions it captures
sub origin($self) {
  'auto.http.mod_perl';
}

# Every request of the server gets its own scopes and root span, whatever
# handles it (ModPerl::Registry or PerlRun scripts, handlers of any kind),
# without changes to the application: Sentry::SDK->init in the startup file
# is enough. A phase handler on the server starts the request as early as
# possible, a cleanup of the request's pool ends it after the response has
# been sent.
sub install($self) {
  return if !Sentry::Internal::Runtime->is_mod_perl2;

  my $check = _load_api();
  return $self->disable($check) if !$check->is_ok;

  # Also the parent process of the workers, which serves no request
  Sentry::Internal::Runtime->runs_web_application;

  logger->warn(
    'Sentry::Integration::ModPerl supports only the prefork MPM;' .
      ' threaded MPMs are untested',
  ) if Apache2::MPM->is_threaded;

  # By name, which each interpreter resolves itself: virtual hosts with an
  # interpreter of their own may inherit the handler. Started at most once
  # per request (see _post_read_request).
  my @servers = _servers();
  $_->push_handlers(PerlPostReadRequestHandler => __PACKAGE__) for @servers;
  $self->activate if @servers || _configured();

  # Initialized during a request (e.g. by a ModPerl::Registry script), whose
  # post-read phase is over: started here, so that what it sets does not
  # stick to the process's scopes, which the following requests start from.
  # mod_perl tells the request with GlobalRequest, the default of SetHandler
  # perl-script.
  my $r = try_catch(sub { Apache2::RequestUtil->request }, sub ($) { undef });
  _post_read_request($r) if $r;
  return;
}

# The servers of this Perl interpreter. In a <Perl> section, the one it
# configures (Apache2::ServerUtil->server is always the main server; mod_perl
# sets the section's server without loading Apache2::PerlSections); the
# virtual hosts defined later inherit its handlers. Afterwards, e.g. in a
# PerlPostConfigRequire file, the main server and every virtual host, which
# no longer inherit from the main server; unless virtual hosts have a Perl
# interpreter of their own (PerlOptions +Parent): mod_perl does not tell
# which interpreter runs the file, and a handler pushed from another
# interpreter fails every request of the server.
sub _servers() {
  my $section = Apache2::PerlSections->server;
  return $section if $section;

  my @servers;
  my $server = Apache2::ServerUtil->server;
  while ($server) {
    if ($server->is_virtual && $server->is_perl_option_enabled('Parent')) {
      logger->warn(_AMBIGUOUS_INTERPRETER) if !_configured();
      return ();
    }
    push @servers, $server;
    $server = $server->next;
  }
  return @servers;
}

# Whether a server names the handler in its configuration
sub _configured() {
  my $server = Apache2::ServerUtil->server;
  while ($server) {
    my $handlers = $server->get_handlers('PerlPostReadRequestHandler');
    return true if any { _is_handler($_) } ($handlers // [])->@*;
    $server = $server->next;
  }
  return false;
}

sub _is_handler($handler) {
  return $handler == \&handler if ref $handler eq 'CODE';
  return $handler eq __PACKAGE__ || $handler eq __PACKAGE__ . '::handler';
}

# For PerlPostReadRequestHandler Sentry::Integration::ModPerl, where the
# SDK cannot register itself (see the documentation)
sub handler($r) {
  return _post_read_request($r);
}

# Whether mod_perl's API is there: Sentry::Integration::Base::COMPATIBLE,
# or a failed Sentry::Result
sub _load_api() {
  for my $module (_API_MODULES) {
    my $unloadable = try_catch(
      sub {
        require (($module =~ s{::}{/}gr) . '.pm');
        undef;
      },
      sub ($error) {
        Sentry::Result->fail(
          Sentry::Internal::Integration::UNLOADABLE,
          "$module: $error",
        );
      },
    );
    return $unloadable if defined $unloadable;
  }
  Apache2::Const->import(-compile => qw(OK DECLINED));

  return Sentry::Integration::Base::requires_api(
    ['Apache2::ServerUtil', qw(server)],
    [
      'Apache2::ServerRec',
      qw(next is_virtual is_perl_option_enabled get_handlers),
    ],
    ['Apache2::MPM', qw(is_threaded)],
    ['Apache2::PerlSections', qw(server)],
    [
      'Apache2::RequestRec',
      qw(
        method unparsed_uri args headers_in status connection notes
        construct_url pnotes pool is_initial_req next handler
      ),
    ],
    ['Apache2::RequestUtil', qw(request)],
    ['Apache2::Connection', qw(aborted)],
    ['APR::Table', qw(get do)],
    ['APR::Pool', qw(cleanup_register)],
  );
}

sub _post_read_request($r) {
  guarded(sub { _start($r) })
    if $r->is_initial_req &&
      !_is_dummy_connection($r) &&
      !$r->pnotes(__PACKAGE__) &&
      Sentry::Scope->get_client->get_integration(__PACKAGE__) &&
      !__PACKAGE__->is_disabled;
  return Apache2::Const::DECLINED();
}

# Apache's parent wakes its children with requests of its own (at graceful
# restarts and stops, and when it reaps idle ones): no one's request, so no
# root span and no session
sub _is_dummy_connection($r) {
  return (
    $r->method eq 'OPTIONS' &&
    ($r->unparsed_uri // '') eq '*' &&
    (scalar $r->headers_in->get('User-Agent') // '') =~
      /\(internal dummy connection\)\z/
  );
}

# The phases of a request are separate calls, so no block can localize the
# scopes: they are set here and restored in a cleanup of the request's pool,
# which runs however the request ends. A PerlCleanupHandler pushed here would
# replace those the configuration has for the request's location.
sub _start($r) {
  my $state = {};
  $r->pnotes(__PACKAGE__, 1);
  $r->pool->cleanup_register(\&_cleanup, [$r, $state]);

  # Only once the cleanup is sure to restore them
  my $context = Sentry::Scope::Context->active->clone;
  # Shared with the scopes before, whose request is not this one
  $context->isolation->start_unit_of_work(request => undef);
  $state->{token} = Sentry::Scope::Context->enter($context);

  my $data =
    $state->{data} = Sentry::Instrumentation::Web::RequestData::ModPerl->new(
      r => $r,
    );
  # Forking a threaded process is not safe
  Sentry::Internal::Runtime->serves_requests(MOD_PERL)
    if !Apache2::MPM->is_threaded;
  $state->{request} = Sentry::Instrumentation::Web::Request->begin(
    data => $data,
    name => http_transaction_name(
      $r->method,
      (split /\?/, $r->unparsed_uri // '/')[0],
    ),
    source => Sentry::Internal::TransactionSource::URL,
    origin => __PACKAGE__->origin,
  );
  return;
}

# Apache and the cleanups after this one see $! and $? as without it
sub _cleanup($args) {
  guarded_callback(sub { _end_request($args->@*) });
  return;
}

sub _end_request($r, $state) {
  my $request = $state->{request};

  guarded(sub { _finish($r, $request) }) if $request;
  $state->{data}->detach if $state->{data};

  # An adopted request may have been started in a block of the application
  # (with_isolation_scope), which restored the scopes when it ended: then
  # the token restores nothing
  $state->{token}->restore if $state->{token};

  # The response is complete: sending no longer delays the client
  guarded(sub { $request->release }) if $request;
  return;
}

# Internal redirects (e.g. $r->internal_redirect, ErrorDocument) end in the
# last request of the chain, which has the status sent
sub _finish($r, $request) {
  my $last = $r;
  $last = $last->next while $last->next;
  my $status = $last->status;

  if ($r->connection->aborted) {
    Sentry::Scope->get_isolation_scope->add_breadcrumb({
      category => 'http',
      level => Sentry::Severity::INFO,
      message => 'The client closed the connection',
    });
  } elsif ($status >= FIRST_SERVER_ERROR && !$request->failed) {
    _capture_handler_error($last, $r, $request);
  }

  $request->finish($status);
  return;
}

# mod_perl and ModPerl::Registry log the exception a handler died with and
# keep its message in the notes; the exception itself is gone. Applications
# instrumented on their own (e.g. CGI::Application) failed the request.
sub _capture_handler_error($last, $r, $request) {
  my $error = _unreported_error($last) // _unreported_error($r) // return;
  Sentry::Internal::Unhandled->capture($error, __PACKAGE__->origin);
  $request->fail;
  return;
}

# Exceptions are captured, not statuses: the error notes only if a Perl
# handler died with them. Other modules note their errors there as well
# (e.g. mod_proxy, whose 502 is the backend's failure, not the
# application's). A die of this process the
# application captured already (`capture_exception($@); die $@`) is not
# reported twice. Without the die handler, which records the dies, the
# error of a response handler of mod_perl counts.
sub _unreported_error($r) {
  my $error = $r->notes->get('error-notes') // return undef;

  # ModPerl::Registry leaves a comma behind its message
  $error =~ s/,\s*\z//;
  return undef if !length $error;

  my $thrown = Sentry::Internal::Stacktrace::Registry->message_ending($error);
  return undef
    if defined $thrown &&
      Sentry::Internal::ReportedExceptions->was_captured($thrown);
  return $thrown // (_PERL_HANDLERS->{$r->handler // ''} ? $error : undef);
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::ModPerl - Requests of a mod_perl 2 server

=head1 SYNOPSIS

=for highlighter language=apacheconf

  # httpd.conf
  PerlPassEnv SENTRY_DSN
  PerlPassEnv SENTRY_RELEASE
  PerlPassEnv SENTRY_ENVIRONMENT
  PerlPostConfigRequire /path/to/startup.pl

=for highlighter language=perl

  # startup.pl
  use Sentry::SDK;
  Sentry::SDK->init({ dsn => $ENV{SENTRY_DSN}, traces_sample_rate => 0.1 });

=head1 DESCRIPTION

A default integration, active when the process runs under mod_perl 2.
Initialized in the startup file, every request of the server runs in its
own isolation and current scope and gets a root span (op
C<http.server>), whatever handles it: L<ModPerl::Registry> or
L<ModPerl::PerlRun> scripts, response handlers of any kind. Applications
need no changes. Applications instrumented on their own, such as
L<CGI::Application> (see L<Sentry::Integration::CGIApplication>), adopt
the request: its span is renamed after their run mode. Apache's
internal dummy connections (C<OPTIONS *>, which the parent sends its
children at graceful restarts and stops and when it reaps idle ones) are
no one's requests: they get neither span nor session.

The span of the request is named after method and path (C<GET
/perl/hello.pl>, source C<url>; ids and tokens in the path become C<*>) and
ends with the HTTP status of the response (attribute
C<http.response.status_code>, status C<error> from 400 on); after an
internal redirect (e.g. C<$r-E<gt>internal_redirect>, C<ErrorDocument>),
with that of its target. Ending it sends it with the spans of the request.
If the client closed the connection before the response was complete, it
keeps the HTTP status of the response, and a breadcrumb says so. If a
handler died (a 5xx status and an C<error-notes> note, as mod_perl and
L<ModPerl::Registry> leave them), its message is captured as unhandled
exception (mechanism C<auto.http.mod_perl>), unless the application
captured the error itself. Only errors of Perl code count, as exceptions
are captured rather than statuses: what other modules note there (e.g.
mod_proxy failing to reach its backend) is left alone. With
L<Sentry::Integration::DieHandler> (enabled by default), a Perl die of the
request; without it, the note of a response handler of mod_perl
(C<SetHandler perl-script> or C<modperl>).

Events captured during the request are held back and sent in the cleanup
phase, after the response has been sent; the worker serves no other request
meanwhile. With L<Sentry::SDK/"background_sender"> 1 and the prefork MPM, a
sender process of each worker sends them instead. The request data of events
contains method, URL, query string, headers and cookies (see
L<Sentry::DataScrubber>); the body only once an application instrumented
on its own (such as L<CGI::Application>) adopted the request.

=head2 Setup

mod_perl hides the environment of the server from Perl: C<SENTRY_DSN>,
C<SENTRY_RELEASE>, C<SENTRY_ENVIRONMENT> and the other C<SENTRY_*>
variables (e.g. C<SENTRY_SEND_DEFAULT_PII>) reach the SDK only through
C<PerlPassEnv> or C<PerlSetEnv>, as in the L</SYNOPSIS>. Without a DSN,
C<init> warns once under mod_perl; an empty one (C<dsn =E<gt> ''>) turns the
SDK off without a warning.

C<Sentry::SDK-E<gt>init> pushes a C<PerlPostReadRequestHandler>, which
starts the request and registers a cleanup of the request's pool that ends
it. C<PerlCleanupHandler>s of the configuration keep running. Initialize
the SDK in the startup file, i.e. in the parent process: the children
forked from it inherit the client, which is safe (see
L<Sentry::SDK/"SENDING">). Initialized later in a child, that child's
following requests are traced, and the request it is initialized in if
mod_perl tells it (C<PerlOptions +GlobalRequest>, the default of
C<SetHandler perl-script>). Without, that request cannot be told apart
from the process: what it sets (e.g. the user) sticks to the following
requests of the child.

Where the handler goes depends on where C<init> runs:

=over

=item * In a C<E<lt>PerlE<gt>> section: on the server, or virtual host, the
section configures.

=item * In a C<PerlPostConfigRequire> or C<PerlRequire> file: on the main
server and every virtual host, unless virtual hosts have a Perl
interpreter of their own (C<PerlOptions +Parent>). mod_perl does not tell
which interpreter runs the file, and a handler registered from another
interpreter would fail every request of a server. So the SDK registers no
handler there and warns at startup, unless a server of the configuration
names it. Name the handler in each server that initializes the SDK this
way:

=for highlighter language=apacheconf

  <VirtualHost ...>
    PerlOptions +Parent
    PerlPostConfigRequire /path/to/startup.pl
    PerlPostReadRequestHandler Sentry::Integration::ModPerl
  </VirtualHost>

=for highlighter language=perl

=back

A request is started once, however often the handler is configured.

Only the prefork MPM is supported and tested, with or without a Perl built
with threads. Under a threaded MPM, mod_perl serves each request with one
interpreter of a pool, so the scopes, which are global to an interpreter,
would stay apart; but sending and flushing at exit are untested there, so
the integration warns at startup.

=head1 FUNCTIONS

=head2 handler

=for highlighter language=apacheconf

  PerlPostReadRequestHandler Sentry::Integration::ModPerl

=for highlighter language=perl

The handler, for virtual hosts that have to name it (see L</Setup>).

=cut
