package Sentry::Integration::CGI;
use Sentry::Internal::Base 'Sentry::Integration::Base';

use Errno                                          qw(ENOTCONN);
use Sentry::Internal::AtExit                       ();
use Sentry::Internal::HttpStatus                   qw(INTERNAL_SERVER_ERROR);
use Sentry::Internal::Integration::CGI::Output     ();
use Sentry::Internal::Process                      ();
use Sentry::Internal::Runtime                      ();
use Sentry::Instrumentation::Web::CGIHeader        ();
use Sentry::Instrumentation                        qw(guarded);
use Sentry::Instrumentation::Web::Request          qw(http_transaction_name);
use Sentry::Instrumentation::Web::RequestData::Env ();
use Sentry::Internal::TransactionSource            ();

# The request this process serves, from the init on; forked children
# inherit it, but neither serve nor end it
my $Serving;
Sentry::Internal::Process->register_test_reset(
  Sentry::Internal::Process::RESET_RUNTIME,
  __PACKAGE__, sub { undef $Serving });

# Of its root spans
sub origin ($self) {'auto.http.cgi'}

# Nothing to patch: a CGI process is one request
sub install ($self) {
  return;
}

# At every init, as the first may have had no client; once per process.
# Servers adopt a request begun before (FCGI when the SDK is initialized
# during one).
sub setup ($self, $client) {
  # perl exits with $! when the script dies: the SDK's must not leak into it
  local $!;    ## no critic (Variables::RequireInitializationForLocalVars)
  return
       if $Serving
    || Sentry::Instrumentation::Web::Request->current
    || !_is_cgi_request();
  guarded(sub {
    $Serving = _begin();
    $self->activate;
  });
  return;
}

# FastCGI processes serve many requests (their STDIN is a listening socket)
sub _is_cgi_request () {
  return
       Sentry::Internal::Runtime->started_as_cgi
    && Sentry::Internal::Runtime->has_cgi_environment
    && !_stdin_listens();
}

# As FCGI tells FastCGI from CGI
sub _stdin_listens () {
  local $!;                ## no critic (Variables::RequireInitializationForLocalVars)
  no warnings 'closed';    ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  return !getpeername(STDIN) && $! == ENOTCONN;
}

# Forked children inherit the request, but its end is the parent's
sub _serving () {
  return $Serving
    && Sentry::Internal::Process->owns($Serving->{owner}) ? $Serving : undef;
}

# The environment is read now: the script may change %ENV, e.g. for
# programs it runs
sub _begin () {
  my $data
    = Sentry::Instrumentation::Web::RequestData::Env->new(environment => \%ENV);
  my $header = Sentry::Instrumentation::Web::CGIHeader->new;
  my $state  = {
    owner   => Sentry::Internal::Process->id,
    header  => $header,
    request => Sentry::Instrumentation::Web::Request->begin(
      data            => $data,
      name            => http_transaction_name($data->method, $data->path),
      source          => Sentry::Internal::TransactionSource::URL,
      origin          => __PACKAGE__->origin,
      response_header => $header,
    ),
  };

  # A tied STDOUT is not the server's, whose CGI header tells the status
  Sentry::Internal::Integration::CGI::Output->watch(\*STDOUT,
    sub ($output) { $header->add_output($output) })
    if !tied *STDOUT && defined fileno STDOUT;
  return $state;
}

# The client has the response once the process exits, after the events
# were sent: within http_timeout, as when a request of a persistent process
# ends. What is left of the response is flushed first, a header buffered
# by a layer above (e.g. :encoding) included. Before the flush at exit,
# which would otherwise wait for the held events first, and for the span
# of the request again afterwards.
sub end_request ($class) {
  my $state = _serving() or return;
  undef $Serving;
  guarded(sub {
    STDOUT->flush if !tied *STDOUT && defined fileno STDOUT;
    my $request = $state->{request};
    $request->finish(_http_status($state->{header}, $request->failed));
    $request->release;
  });
  return;
}

Sentry::Internal::AtExit->register(Sentry::Internal::AtExit::END_REQUESTS,
  __PACKAGE__, sub { __PACKAGE__->end_request });

# The server answers a script that died before the end of its header with
# 500; one that printed none at all may have written it otherwise (e.g.
# with syswrite)
sub _http_status ($header, $failed) {
  return $header->http_status if $header->ended;
  return $failed ? INTERNAL_SERVER_ERROR : undef;
}

Sentry::Internal::Base::clean_namespace(__PACKAGE__);

1;

=encoding utf8

=head1 NAME

Sentry::Integration::CGI - The request of a CGI process

=head1 SYNOPSIS

  #!/usr/bin/perl
  use CGI;
  use Sentry::SDK;

  Sentry::SDK->init({ dsn => '...', traces_sample_rate => 0.1 });

  my $q = CGI->new;
  print $q->header, 'Hello';

=head1 DESCRIPTION

A default integration, active in processes a web server started as CGI
script (C<GATEWAY_INTERFACE> C<CGI/1.1> from the start), not in FastCGI
processes, under mod_perl or in servers written in Perl that put each
request into C<%ENV>. From L<Sentry::SDK/"init"> on, the process is one request: its
events carry the request data of the CGI environment (method, URL, query
string, headers and cookies, as read at C<init>), and it gets a root
span (op C<http.server>, named after method and path with ids and tokens
replaced by C<*>, source C<url>).

The span ends when the process exits, with the HTTP status of the
CGI header the script printed on C<STDOUT> (its C<Status> header or
non-parsed status line, 302 for a C<Location> of another site, else 200;
none for a C<Location> of the same site, which depends on the server). A
script that dies ends it with C<error>, and with 500 if it had
not printed its header yet. Events are held back until then and sent
within L<Sentry::SDK/"http_timeout"> in all; the server completes the
response when the process exits.

Applications instrumented on their own, such as L<CGI::Application>, a PSGI
application under L<Plack::Handler::CGI> with
L<Plack::Middleware::SentrySDK>, or a FastCGI loop run as CGI script, adopt
this request and give it their name; no second span is started.
L<CGI::Application::Plugin::Sentry> initializes the SDK only inside the
application's C<run>: the request then begins there.

The status is read with a L<PerlIO::via> layer on C<STDOUT>, which passes
the output on unchanged; layers the script adds go on top of it. It is not
read from a tied C<STDOUT>, nor from one that has a character layer
(C<:utf8>, C<:encoding>, e.g. of C<use open ':std'>) when C<init> runs:
initialize the SDK first.

=cut
