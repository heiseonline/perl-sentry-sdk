# NAME

Sentry::SDK - sentry.io integration

# SYNOPSIS

    use Sentry::SDK;

    Sentry::SDK->init({
      dsn => "https://examplePublicKey@o0.ingest.sentry.io/0",

      # Adjust this value in production
      traces_sample_rate => 1.0,
    });

# DESCRIPTION

Captures errors and messages and records performance data (spans)
and sends them to [Sentry](https://sentry.io), following
[Sentry's SDK specification](https://develop.sentry.dev/sdk/).

This is the reference of the API and the options. [Sentry::SDK::Manual](https://metacpan.org/pod/Sentry%3A%3ASDK%3A%3AManual)
shows how to set the SDK up for each kind of application (scripts, CGI,
FastCGI, mod\_perl, PSGI, Mojolicious) and how to use it. Upgrading from
1.x: see the migration guide,
[MIGRATION.md](https://github.com/heiseonline/perl-sentry-sdk/blob/master/MIGRATION.md).

# WITHOUT CLIENT

Before ["init"](#init), after an `init` without DSN and after ["close"](#close), every
function of this module, of [Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope), ["logger"](#logger) and ["metrics"](#metrics)
works without dying or warning and sends nothing. Scope data (tags, user,
...) is kept as usual, but breadcrumbs are not recorded and the callback of
["configure\_scope"](#configure_scope) is not called, as the
[spec](https://develop.sentry.dev/sdk/foundations/client/) says for a
disabled SDK. Functions returning objects or names
(the scopes, ["logger"](#logger), ["metrics"](#metrics), ["http\_transaction\_name"](#http_transaction_name)) return
them as with a client; the others return:

- `undef`: the `capture_*` functions, ["capture\_check\_in"](#capture_check_in),
["last\_event\_id"](#last_event_id), [get\_traceparent](#get_traceparent-get_baggage),
[get\_baggage](#get_traceparent-get_baggage), and
["get\_current\_span"](#get_current_span) outside of a span (in a request served by a web
integration: the request's [Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan))
- a [Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan), which records and sends nothing when it
ends: ["start\_span"](#start_span)
- true: ["flush"](#flush), ["close"](#close) (nothing is pending)
- what the callback returns: ["with\_scope"](#with_scope), ["with\_isolation\_scope"](#with_isolation_scope),
["continue\_trace"](#continue_trace), ["new\_trace"](#new_trace), ["monitor"](#monitor) (which sends no check-ins)
- nothing: the functions setting data, ["add\_breadcrumb"](#add_breadcrumb),
[start\_session](#start_session-end_session),
[end\_session](#start_session-end_session), the methods of ["logger"](#logger) and
["metrics"](#metrics)

["get\_client"](#get_client) returns a client that is not active: a
[Sentry::Client::NoOp](https://metacpan.org/pod/Sentry%3A%3AClient%3A%3ANoOp), or the closed client.

# SCOPES

Data attached to events (tags, the user, contexts, extra data,
breadcrumbs, feature flags, the active span) lives in scopes. As
[Sentry's scope model](https://develop.sentry.dev/sdk/foundations/state-management/scopes/)
describes, this SDK has three of them in effect at any time:

- global scope

    One per process. Data that applies to every event; the client lives here.

- isolation scope

    One per unit of work: a request (the framework plugins clone one for every
    request) or a job (["with\_isolation\_scope"](#with_isolation_scope)). ["set\_tag, set\_tags"](#set_tag-set_tags), ["set\_user"](#set_user),
    ["add\_breadcrumb"](#add_breadcrumb), ["add\_feature\_flag"](#add_feature_flag), ["configure\_scope"](#configure_scope) etc. write here.
    It also holds the id of the last event (["last\_event\_id"](#last_event_id)) and the trace
    that errors outside of spans are linked by.

- current scope

    One per block of code (["with\_scope"](#with_scope)) and per active span: starting a
    span forks it (see
    [current scope](https://develop.sentry.dev/sdk/foundations/state-management/scopes/#current-scope)),
    the fork holds the span and is in effect until the span ends. What is set
    on the current scope meanwhile ([get\_current\_scope](#get_global_scope-get_isolation_scope-get_current_scope))
    belongs to the
    span and its events and ends with it.

An event gets the data of all three, in the order global, isolation,
current: data of a later scope wins, and data given to the capture call
wins over all of them. Breadcrumbs of all three are combined in the order
they were added; feature flags of a later scope count as evaluated after
those of an earlier one.

Switching scopes uses Perl's `local`: a block (["with\_scope"](#with_scope),
["with\_isolation\_scope"](#with_isolation_scope)) restores the previous scopes however it is
left, also by an exception.

Callbacks of non-blocking code run after the block that registered them has
been left. Callbacks of [Mojo::Promise](https://metacpan.org/pod/Mojo%3A%3APromise), [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) timers and
non-blocking [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent) requests take the scopes along (see
[Sentry::Integration::MojoIOLoop](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoIOLoop)), as do those of [AnyEvent](https://metacpan.org/pod/AnyEvent) (see
[Sentry::Integration::AnyEvent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AAnyEvent)), [AnyEvent::HTTP](https://metacpan.org/pod/AnyEvent%3A%3AHTTP) requests, [Future](https://metacpan.org/pod/Future)s
and `await` of [Future::AsyncAwait](https://metacpan.org/pod/Future%3A%3AAsyncAwait) (see [Sentry::Integration::Future](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AFuture))
and [IO::Async](https://metacpan.org/pod/IO%3A%3AAsync) (see [Sentry::Integration::IOAsync](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AIOAsync)); for others use
["bind\_scopes" in Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope#bind_scopes). Threads of [Coro](https://metacpan.org/pod/Coro) start with clones of
the scopes they were created in and keep them to themselves, whichever
thread runs when (see [Sentry::Integration::Coro](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ACoro)). The isolation and
current scope in effect are a [Sentry::Scope::Context](https://metacpan.org/pod/Sentry%3A%3AScope%3A%3AContext), which code that
runs later, but in no block of its own, can take along and put in effect.

# TRACING

With ["traces\_sample\_rate"](#traces_sample_rate) or ["traces\_sampler"](#traces_sampler) set, the SDK records
spans and sends them as
[spans](https://develop.sentry.dev/sdk/telemetry/spans/) (version 2,
streamed): there are no transactions. A unit of
work (a request, a job, a script) is a root span, a span without parent;
the framework integrations start one per request and child spans for
outgoing HTTP requests, database queries, templates etc. ["start\_span"](#start_span)
starts spans of the application's own code. Sentry needs to be 26.8 or
newer (also self-hosted): older versions drop these spans without a word.

Sampling is decided once per root span, when it starts (see
["traces\_sample\_rate"](#traces_sample_rate), ["traces\_sampler"](#traces_sampler)); its children follow. Spans
that are not sampled, or ignored (see ["ignore\_spans"](#ignore_spans)), are
[Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan)s: they record nothing, but pass the trace on.
Children of an ignored span become children of its parent.

A span is sent once it has ended, after ["before\_send\_span"](#before_send_span). Ended spans
wait in a buffer per trace, which is sent once the root span of the trace
has ended (e.g. as a request ends), once it holds 1000 spans or about
1 MB, and all of it once its oldest span has waited
["batch\_flush\_interval"](#batch_flush_interval) (5 seconds by default). Perl has no flusher
thread: the interval is checked whenever a span ends and where
integrations wait for work, and
["flush"](#flush) and ["close"](#close) (also at exit) send what is left. An envelope carries spans of one trace only, with
its dynamic sampling context frozen when they are sent, and at most 1000
spans and about 1 MB: Relay rejects all spans of an envelope beyond its
size limit, 1 MiB for a span item by the
[spec](https://develop.sentry.dev/sdk/foundations/envelopes/#size-limits).
A span of about 1 MB or more is cut to fit: the largest strings of its
attributes to the same length, then its largest lists are left out (its
name and links are not cut).
Strings of attributes (also of logs and metrics) are cut after 100,000
characters anyway, not after ["max\_value\_length"](#max_value_length).

Without transactions, ["before\_send"](#before_send) no longer sees the traces of
requests; what it dropped by URL, header or tag is decided elsewhere.
The root span of a request starts with what describes the request,
scrubbed: `http.request.method`, `url.full`, `url.path`,
`url.scheme`, `url.query`, `user_agent.original` and a few headers as
`http.request.header.<name>` (see
[attributes at span start](https://develop.sentry.dev/sdk/telemetry/spans/#attributes-at-span-start)).
["ignore\_spans"](#ignore_spans) drops spans by name and these attributes;
["traces\_sampler"](#traces_sampler) gets them, too, and the request unscrubbed with all its
headers, and can return 0. Requests of method `OPTIONS` get no root span
(see ["trace\_options\_requests"](#trace_options_requests)), health checks are ignored (see
["trace\_health\_checks"](#trace_health_checks)), and ["trace\_ignore\_status\_codes"](#trace_ignore_status_codes) drops
those answered with a status of no interest. A decision taken
later, e.g. once the run mode of a request is known, ignores the request's
spans with ["ignore\_current\_request"](#ignore_current_request).

    Sentry::SDK->init({
      traces_sample_rate => 0.2,
      ignore_spans => [{ attributes => { 'url.path' => qr{/health\z} } }],
      traces_sampler => sub ($context) {
        my $agent = $context->{'http.request.header.user-agent'} // [];
        return 0 if grep { /\bmonitoring\b/ } @$agent;
        return $context->{default_sample_rate};
      },
    });

    sub cgiapp_prerun($self, $run_mode) {
      Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
    }

A span is sent only by the process that started it: spans a forked child
starts under a span of its parent are sent by the child, as children of
that span, while the copies of the parent's spans ending in the child
(e.g. at its exit) are not sent twice.

    my $span = Sentry::SDK->start_span({ name => 'resize images' });
    ...;
    $span->end;

# DISTRIBUTED TRACING

A service called by another one continues its trace, so that Sentry shows
one trace across both: the caller's `http.client` span is the parent of the
callee's root span, and the callee follows the caller's sampling decision.
This works without configuration between services using this SDK or
another Sentry SDK (see
[trace propagation](https://develop.sentry.dev/sdk/foundations/trace-propagation/)):

- outgoing requests

    [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny), [LWP::UserAgent](https://metacpan.org/pod/LWP%3A%3AUserAgent), [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent) and [AnyEvent::HTTP](https://metacpan.org/pod/AnyEvent%3A%3AHTTP)
    requests carry the `sentry-trace` and `baggage` headers (see
    ["trace\_propagation\_targets"](#trace_propagation_targets)), and the W3C `traceparent` header with
    ["propagate\_traceparent"](#propagate_traceparent). Entries of other vendors in a `baggage`
    header the application sets are kept.

- incoming requests

    The framework and server integrations (Mojolicious, Plack, CGI::Application,
    mod\_perl, FastCGI) continue the trace of the `sentry-trace` and `baggage`
    headers of a request. Malformed headers are ignored: the request starts a
    trace of its own.

- processes

    A process started with the environment variables `SENTRY_TRACE` and
    `SENTRY_BAGGAGE` (the values of the headers) continues their trace from
    ["init"](#init) on, e.g. a job run by a traced service. Commands run with
    backticks, [IPC::Open2](https://metacpan.org/pod/IPC%3A%3AOpen2), [IPC::Open3](https://metacpan.org/pod/IPC%3A%3AOpen3) or [IPC::Cmd](https://metacpan.org/pod/IPC%3A%3ACmd) get them from
    [Sentry::Integration::Subprocess](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ASubprocess).

- other units of work

    Messages of a job queue and the like continue a trace with
    ["continue\_trace"](#continue_trace); ["get\_traceparent, get\_baggage"](#get_traceparent-get_baggage) give the
    values to pass on, e.g. in HTML meta tags for a browser SDK.

The incoming sampling decision applies even if ["traces\_sample\_rate"](#traces_sample_rate) is
0; without one, the service decides with its own rate. A public service
whose callers are not trusted can decide with its own rate anyway (see
["trust\_incoming\_sampling"](#trust_incoming_sampling)). All services of a
trace decide with the same random number, so services with the same rate
keep or drop a trace together. With tracing disabled (no
["traces\_sample\_rate"](#traces_sample_rate)), a service still passes the trace on, and its
errors are linked to it; outside of spans, it leaves the decision to the
services it calls. With a ["traces\_sample\_rate"](#traces_sample_rate) of 0, it passes on a
negative decision there as well
([spec](https://develop.sentry.dev/sdk/foundations/trace-propagation/#spec-default-propagation)).

The [dynamic sampling context](https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/)
(release, environment, name of the root span, sample rate etc. of the
service that started the trace) is passed on in the `baggage` header
unchanged and sent with every event of the trace, so that Sentry samples
whole traces. Names made from URLs (source `url`) are left out of it, as
they may contain ids.

Traces of other Sentry organizations are not continued (see ["org\_id"](#org_id)).

# SENDING

Where an application serves many requests in one process, a sender process
sends its events in the background, as the [transport
spec](https://develop.sentry.dev/sdk/foundations/transport/#background-sending)
asks: the SDK hands each envelope to it through a socket and returns at
once, so neither the response nor the worker waits for Sentry. That is the
case under [Plack::Middleware::SentrySDK](https://metacpan.org/pod/Plack%3A%3AMiddleware%3A%3ASentrySDK) (unless the server runs the
application once, as [Plack::Handler::CGI](https://metacpan.org/pod/Plack%3A%3AHandler%3A%3ACGI) does), also with the
Mojolicious plugin or [CGI::Application](https://metacpan.org/pod/CGI%3A%3AApplication) served by a PSGI server, and with
a FastCGI loop ([Sentry::Integration::FCGI](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AFCGI)); each of them tells the SDK
when it starts serving a request. Under mod\_perl
([Sentry::Integration::ModPerl](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AModPerl)) events are sent in the cleanup phase
after the response instead, unless ["background\_sender"](#background_sender) is 1: a sender per
worker costs memory (see below), and an Apache runs many workers. The
daemons of Mojolicious send in the background of their event loop anyway.

Each process gets its own sender on its first event, also each worker a
preforking server forks; a worker never uses the sender of its parent. The
sender is a new perl process (started with the perl, the `@INC` and the
taint mode of the worker) rather than a copy of the worker: it loads only
the transport and [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny), [IO::Socket::SSL](https://metacpan.org/pod/IO%3A%3ASocket%3A%3ASSL) only for an https DSN,
not the worker's memory. Measured with an https DSN, that is about 25 MB
resident per worker, about 17 MB of it the sender's own memory and the rest
shared libraries, whose pages all senders share; an http DSN costs less,
without TLS. One sender shared by all workers of a server
would cost less, but is not implemented. It closes the files of the
worker, ignores the signals a server sends its process group, and ends
once its worker has ended and it has sent what it got, within
["shutdown\_timeout"](#shutdown_timeout); a child the worker forked without `exec` keeps it
until that child ends or sends an event itself. It is started detached,
so it is no child of the worker: the application's `wait` never sees it,
and it leaves no zombie, also with `$SIG{CHLD}` ignored. `ps` shows it
as `sentry sender of` the worker's pid.

Relative directories in `@INC` (`perl -Ilib`) are taken as of the
working directory when the SDK was loaded, so a worker changing its
directory later starts its sender with the same modules. The sender
inherits the worker's environment, but for the variables describing a
request (CGI and FastCGI headers, `HTTP_PROXY` among them), the proxy
variables (the proxy is part of the configuration, see ["http\_proxy,
https\_proxy"](#http_proxy-https_proxy)) and `PERL5OPT`, whose modules (e.g.
[Sentry::SDK::Auto](https://metacpan.org/pod/Sentry%3A%3ASDK%3A%3AAuto)) are the worker's. The rest is kept on purpose:
TLS and resolver settings (`SSL_CERT_FILE`, `OPENSSL_CONF`,
`RES_OPTIONS` ...) may be needed to reach Sentry, which an allowlist
would miss. Under taint mode it runs with `PATH` set to `/usr/bin:/bin`
and without `IFS`, `CDPATH`, `ENV` and `BASH_ENV`.

The sender sends one envelope after the other, keeping the connection to
Sentry open, and applies the rate limits, the suspension after network
errors and the client reports itself, as the worker does without it. At
most ["transport\_queue\_size"](#transport_queue_size) envelopes wait for it; further ones are
dropped (`queue_overflow`). If it ends unexpectedly, the envelopes it got
are lost (`internal_sdk_error`), those it did not get yet are sent by the
worker itself, as are the following ones until another sender starts with
the next event, at most every 30 seconds. When Sentry is slow (e.g. at
exit), events are sent before spans. If it cannot start at all
(e.g. no `fork`, or the new perl cannot load the SDK), the process sends
without it, as described next. ["background\_sender"](#background_sender) turns it off.

As it ignores `TERM`, a service manager that signals the whole process
group or cgroup (systemd's default `KillMode=control-group`) cannot stop
it early: it ends on its own once its worker is gone, at most
["shutdown\_timeout"](#shutdown_timeout) seconds later, dropping what it has not sent by then
with a warning. With a slow or unreachable Sentry, a restart of the
service may take that much longer.

Everywhere else, i.e. in scripts, under CGI and on Windows, starting a
process would cost more than it saves: events are sent with [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny),
and the application waits for the response, at most ["http\_timeout"](#http_timeout)
seconds. Inside a running [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) of an application using
Mojolicious (its daemons, also preforking ones), they are sent in the
background of the loop with [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent) instead, at most 30 at a
time; further ones are dropped.

Without sender process, events of a request (of a CGI script, or served
by [CGI::Application::Plugin::Sentry](https://metacpan.org/pod/CGI%3A%3AApplication%3A%3APlugin%3A%3ASentry) or [Plack::Middleware::SentrySDK](https://metacpan.org/pod/Plack%3A%3AMiddleware%3A%3ASentrySDK))
are held back and sent when the response is complete, at most
["transport\_queue\_size"](#transport_queue_size) of them. No request is started after
["http\_timeout"](#http_timeout) seconds, so a request started just before may take up
to twice that; the rest follows with the next request. If the request
dies, they are sent before the exception leaves the SDK, so that a
persistent process does not keep them until its next request; the error
page waits for that at most ["http\_timeout"](#http_timeout) seconds in all. Pending
events are sent at a normal exit of the process (also of a prefork worker
stopped gracefully), within ["shutdown\_timeout"](#shutdown_timeout); with a sender process,
the exit waits until it has sent them. `QUIT`, which stops the processes
of Mojolicious' `prefork` and `hypnotoad` gracefully, is ignored
meanwhile. Exits that skip `END` blocks (`POSIX::_exit`, `exec`,
`kill -9`) lose what was not handed over yet.
A forked child never sends events of its parent.

A request that fails without response for a reason that may be gone a
moment later (a refused, reset or unreachable connection, one closed
without response, e.g. a kept connection Sentry closed meanwhile) is sent
again, as the
[spec](https://develop.sentry.dev/sdk/foundations/client-reports/#how-to-handle-failed-requests)
allows for network errors. In the background, where no application waits
(a sender process, or a [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) on a timer of the loop), the
pauses double from about 0.2 seconds (0.2, 0.4, 0.8, ...) as long as the
attempts end within 30 seconds of the first one, so that an envelope
outlives a restart of Sentry or its proxy. Meanwhile the envelope still
counts as pending: the sender process sends the envelopes behind it
afterwards, in a [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) it is one of the 30 requests at most.
Where the application waits for the request, it is sent again once only,
after about 0.2 seconds, and all attempts together stay within
["http\_timeout"](#http_timeout) from the first one, so that an outage costs a CGI script,
which no suspension outlives, little with every event: waiting for a
request takes no longer than without retries, though a refused connection
now costs about 0.2 seconds instead of none, and a timeout uses up that
time. The pauses vary by up to a quarter, so that the workers of a server
do not come back at once. ["flush"](#flush) waits for them at most its timeout,
while they go on; at exit ["shutdown\_timeout"](#shutdown_timeout) ends them, also those of a
sender process whose worker ended, and of a Mojolicious worker leaving its
loop. A retry starts only with a quarter of a second left, and not once
other requests found Sentry unreachable (see the suspension below) or
rate limiting what the envelope holds. During a longer outage, envelopes
pile up behind the ones retried: they wait in the queue of the sender
process or are dropped once 30 are pending in a [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop)
(`queue_overflow`), until the retries give up and sending is suspended. Only when the
last attempt failed is the envelope lost (`network_error`), and only then
does it count for the suspension below. Not retried are failed name
resolution, which no timeout bounds, TLS failures (e.g. an untrusted
certificate), and whatever Sentry answered, as the spec has it: a rejected
envelope (`send_error`, also for a 5xx response) or a rate limited one is
never sent again. Neither are failures of the SDK or its HTTP client (an
unusable URL or proxy, missing TLS modules or certificates, a response too
large to read): the envelope is lost as `internal_sdk_error` and sending
is not suspended, as such a failure says nothing about Sentry. A broken
configuration, which fails every envelope alike (an unusable URL or
proxy, missing TLS modules or certificates), is warned about once per
process; other such failures are logged with debug only. A retried
envelope may arrive twice if Sentry took it but the connection broke
before its response: Sentry discards an event whose id it already has,
logs, metrics and spans would arrive twice.

While Sentry rate-limits the project (`X-Sentry-Rate-Limits`, or
`Retry-After` on status 429), events of the limited categories are
dropped, for at most an hour per response: a longer limit (e.g. of an
exhausted quota) costs a rejected request per hour, while a broken proxy's
header cannot silence the SDK for good. After repeated network errors,
events are dropped for a while (2 seconds, doubling up to 5 minutes),
whichever way they are sent: by the application, by a sender process or in
the background of [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop). Timeouts in the background of the loop,
which a handler blocking it causes as well, and requests cut short by the
timeout of ["flush"](#flush) never suspend sending. A forked child keeps the
suspensions of its parent. Whatever is dropped is counted and reported to
Sentry (see ["send\_client\_reports"](#send_client_reports)).

While Sentry rate-limits, sending is suspended or envelopes pile up, the
SDK also samples fewer traces, so that it adds less to the load on
its own (see ["enable\_backpressure\_handling"](#enable_backpressure_handling)).

For tests of an application, [Sentry::Test](https://metacpan.org/pod/Sentry%3A%3ATest) captures what it sends
instead:

    use Sentry::Test;

    my $sentry = Sentry::Test->start;

    # ... exercise the application, e.g. with Test::Mojo ...

    is $sentry->last_event->{message}, 'something went wrong';
    is_deeply $sentry->discarded_events, [];
    $sentry->clear;

# INTEGRATIONS

Integrations instrument other modules. The default ones are enabled by
["init"](#init) and become active once the application loads the module they
instrument, before or after `init`; they never load it themselves. Their
own code is loaded only then, too: a CGI script compiles only those it
needs. An
integration that does not fit the installed version of its module warns
once and switches itself off. See ["integrations"](#integrations),
["disabled\_integrations"](#disabled_integrations) and ["default\_integrations"](#default_integrations) to configure them.

Web frameworks and servers:

- [Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK)

    Plugin for [Mojolicious](https://metacpan.org/pod/Mojolicious) applications.

- [CGI::Application::Plugin::Sentry](https://metacpan.org/pod/CGI%3A%3AApplication%3A%3APlugin%3A%3ASentry), [Sentry::Integration::CGIApplication](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ACGIApplication)

    Every [CGI::Application](https://metacpan.org/pod/CGI%3A%3AApplication) (default; the plugin adds initialization from
    the application's parameters).

- [Plack::Middleware::SentrySDK](https://metacpan.org/pod/Plack%3A%3AMiddleware%3A%3ASentrySDK)

    Middleware for PSGI applications.

- [Sentry::Integration::FCGI](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AFCGI)

    FastCGI loops of [FCGI](https://metacpan.org/pod/FCGI) and [CGI::Fast](https://metacpan.org/pod/CGI%3A%3AFast) (default).

- [Sentry::Integration::CGI](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ACGI)

    The request of a CGI script (default).

- [Sentry::Integration::ModPerl](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AModPerl)

    Every request of a mod\_perl 2 server (default).

- [Sentry::Integration::NetServer](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetServer)

    The parent of a preforking [Net::Server](https://metacpan.org/pod/Net%3A%3AServer), e.g. Starman's master
    (default): sends its logs and metrics while it runs.

Databases, caches, HTTP clients and templates (all default):

- [Sentry::Integration::DBI](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADBI)

    Statements, transactions and connections of [DBI](https://metacpan.org/pod/DBI).

- [Sentry::Integration::DBIxClass](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADBIxClass)

    The result sources of [DBIx::Class](https://metacpan.org/pod/DBIx%3A%3AClass) statements, on the spans of the DBI
    integration, and its transactions (`txn_do`) and savepoints.

- [Sentry::Integration::MongoDB](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMongoDB)

    Commands of the official [MongoDB](https://metacpan.org/pod/MongoDB) driver.

- [Sentry::Integration::Elasticsearch](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AElasticsearch)

    Requests of [Search::Elasticsearch](https://metacpan.org/pod/Search%3A%3AElasticsearch).

- [Sentry::Integration::NetLDAP](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetLDAP)

    Operations of [Net::LDAP](https://metacpan.org/pod/Net%3A%3ALDAP).

- [Sentry::Integration::Redis](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ARedis)

    Commands of [Redis](https://metacpan.org/pod/Redis) and [Redis::Fast](https://metacpan.org/pod/Redis%3A%3AFast).

- [Sentry::Integration::CacheMemcached](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ACacheMemcached)

    Operations of [Cache::Memcached](https://metacpan.org/pod/Cache%3A%3AMemcached).

- [Sentry::Integration::LwpUserAgent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALwpUserAgent)

    Requests of [LWP::UserAgent](https://metacpan.org/pod/LWP%3A%3AUserAgent) (and [LWP::Simple](https://metacpan.org/pod/LWP%3A%3ASimple), [WWW::Mechanize](https://metacpan.org/pod/WWW%3A%3AMechanize)).

- [Sentry::Integration::MojoUserAgent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoUserAgent)

    Requests of [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent).

- [Sentry::Integration::AnyEventHTTP](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AAnyEventHTTP)

    Requests of [AnyEvent::HTTP](https://metacpan.org/pod/AnyEvent%3A%3AHTTP).

- [Sentry::Integration::GraphQLClient](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AGraphQLClient)

    Requests of [GraphQL::Client](https://metacpan.org/pod/GraphQL%3A%3AClient): the operation on the span of its HTTP
    request, a request that failed as a context of the events of the unit of
    work.

- [Sentry::Integration::NetApnsSimple](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetApnsSimple)

    Push notifications sent with [Net::APNS::Simple](https://metacpan.org/pod/Net%3A%3AAPNS%3A%3ASimple).

- [Sentry::Integration::MojoTemplate](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoTemplate)

    Rendering of [Mojo::Template](https://metacpan.org/pod/Mojo%3A%3ATemplate).

- [Sentry::Integration::TemplateToolkit](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ATemplateToolkit)

    Rendering of [Template](https://metacpan.org/pod/Template) (Template Toolkit).

- [Sentry::Integration::HttpTiny](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AHttpTiny)

    Requests of [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny), other than the SDK's own.

- [Sentry::Integration::SoapLite](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ASoapLite)

    Calls of [SOAP::Lite](https://metacpan.org/pod/SOAP%3A%3ALite).

- [Sentry::Integration::NetFTP](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetFTP)

    Commands of [Net::FTP](https://metacpan.org/pod/Net%3A%3AFTP).

- [Sentry::Integration::NetSMTP](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetSMTP)

    Commands of [Net::SMTP](https://metacpan.org/pod/Net%3A%3ASMTP).

- [Sentry::Integration::MIMELite](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMIMELite)

    Messages sent with [MIME::Lite](https://metacpan.org/pod/MIME%3A%3ALite).

- [Sentry::Integration::HTMLTemplate](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AHTMLTemplate)

    Parsing and rendering of [HTML::Template](https://metacpan.org/pod/HTML%3A%3ATemplate).

- [Sentry::Integration::HTMLTemplatePro](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AHTMLTemplatePro)

    Rendering of [HTML::Template::Pro](https://metacpan.org/pod/HTML%3A%3ATemplate%3A%3APro).

- [Sentry::Integration::LibXSLT](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALibXSLT)

    Stylesheets of [XML::LibXSLT](https://metacpan.org/pod/XML%3A%3ALibXSLT).

- [Sentry::Integration::ImageMagick](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AImageMagick)

    Reading, writing and processing images with [Image::Magick](https://metacpan.org/pod/Image%3A%3AMagick) and
    `Graphics::Magick`.

- [Sentry::Integration::NetAmazonS3](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetAmazonS3)

    Operations of [Net::Amazon::S3](https://metacpan.org/pod/Net%3A%3AAmazon%3A%3AS3) and [Net::Amazon::S3::Client](https://metacpan.org/pod/Net%3A%3AAmazon%3A%3AS3%3A%3AClient).

- [Sentry::Integration::ArchiveZip](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AArchiveZip)

    Reading, writing and extracting archives with [Archive::Zip](https://metacpan.org/pod/Archive%3A%3AZip).

Logging (default, see [Sentry::Integration::Logging](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALogging)):

- [Sentry::Integration::MojoLog](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoLog)

    Messages of [Mojo::Log](https://metacpan.org/pod/Mojo%3A%3ALog).

- [Sentry::Integration::Log4perl](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALog4perl)

    Messages of [Log::Log4perl](https://metacpan.org/pod/Log%3A%3ALog4perl).

Runtime (default):

- [Sentry::Integration::DieHandler](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADieHandler)

    Stack traces of string exceptions, and exceptions that end the program.

- [Sentry::Integration::Modules](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AModules)

    The modules loaded and their versions, as `modules` of errors and
    messages.

- [Sentry::Integration::HiddenFrames](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AHiddenFrames)

    The application's own stack traces ([Carp](https://metacpan.org/pod/Carp), [Devel::StackTrace](https://metacpan.org/pod/Devel%3A%3AStackTrace),
    [Mojo::Exception](https://metacpan.org/pod/Mojo%3A%3AException)) as without the SDK, whose wrappers would be among their
    frames.

- [Sentry::Integration::MojoIOLoop](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoIOLoop)

    Scopes of callbacks of [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop), [Mojo::Promise](https://metacpan.org/pod/Mojo%3A%3APromise) and non-blocking
    [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent) requests, and their errors.

- [Sentry::Integration::AnyEvent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AAnyEvent)

    Scopes of callbacks of [AnyEvent](https://metacpan.org/pod/AnyEvent) watchers, condition variables,
    [AnyEvent::Handle](https://metacpan.org/pod/AnyEvent%3A%3AHandle) and [AnyEvent::DNS](https://metacpan.org/pod/AnyEvent%3A%3ADNS), with any backend.

- [Sentry::Integration::Future](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AFuture)

    Scopes of callbacks of [Future](https://metacpan.org/pod/Future)s and of `await` in async subs of
    [Future::AsyncAwait](https://metacpan.org/pod/Future%3A%3AAsyncAwait).

- [Sentry::Integration::IOAsync](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AIOAsync)

    Scopes of callbacks given to [IO::Async](https://metacpan.org/pod/IO%3A%3AAsync) loops and of the event handlers
    of its notifiers, with any loop class.

- [Sentry::Integration::Coro](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ACoro)

    Scopes of their own for every [Coro](https://metacpan.org/pod/Coro) thread.

- [Sentry::Integration::FunctionsToTrace](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AFunctionsToTrace)

    Spans for the functions of ["functions\_to\_trace"](#functions_to_trace) (enabled by that option).

- [Sentry::Integration::Subprocess](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ASubprocess)

    Commands run with backticks, `qx//`, [IPC::Open2](https://metacpan.org/pod/IPC%3A%3AOpen2), [IPC::Open3](https://metacpan.org/pod/IPC%3A%3AOpen3) and
    [IPC::Cmd](https://metacpan.org/pod/IPC%3A%3ACmd) (not `system` and `exec`).

## Outgoing HTTP requests

The integrations of HTTP clients ([Sentry::Integration::HttpTiny](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AHttpTiny),
[Sentry::Integration::LwpUserAgent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALwpUserAgent), [Sentry::Integration::MojoUserAgent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoUserAgent),
[Sentry::Integration::AnyEventHTTP](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AAnyEventHTTP), [Sentry::Integration::NetApnsSimple](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ANetApnsSimple))
record a request as the
[HTTP client spec](https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/)
says:

- a span (op `http.client`, while a span is active), named
`METHOD scheme://host/path`, with the attributes `url.full` (the whole
URL), `http.query` (with its `?`; the values of both only with
["send\_default\_pii"](#send_default_pii)), `http.request.method`,
`server.address`, `server.port`, `http.response.status_code` and
`http.response.body.size`; its status is `error` from 400 on and for a
request that failed without response. A request outside of any span gets
none; the client report counts it as `no_parent_span`
([spans](https://develop.sentry.dev/sdk/telemetry/spans/#client-reports)).
- a breadcrumb (type and category `http`) with `url` (without query),
`http.query`, `http.request.method`, `http.response.status_code` and
`http.response.body.size`, at level `info` for 2xx and 3xx,
`warning` for 4xx and `error` for 5xx.
- an error for a failed request (5xx), see ["capture\_failed\_requests"](#capture_failed_requests).

Requests to the endpoints of the ["dsn"](#dsn) (below `/api/<project id>/`
on its host and port) are left alone, whoever sends them: no span,
breadcrumb, trace headers or error event, as the spec asks.

URLs are recorded without credentials, with the values of sensitive
parameters of query and fragment filtered
([URLs](https://develop.sentry.dev/sdk/foundations/client/data-collection/#urls)),
and without ["send\_default\_pii"](#send_default_pii) with the path segments that look like
tokens (UUIDs, hex ids, long random strings) replaced by `*`, e.g.
`https://example.com/reset/*`. Requests carry the trace headers, see
["DISTRIBUTED TRACING"](#distributed-tracing).

Own integrations are written with [Sentry::Integration::Base](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ABase).

# RELEASE HEALTH

With a ["release"](#release), the SDK sends
[sessions](https://develop.sentry.dev/sdk/telemetry/sessions/), from which
Sentry shows the health of a release: how many runs or requests had errors,
died of an unhandled one or crashed, by sessions and by users. This needs no
configuration (["auto\_session\_tracking"](#auto_session_tracking)).

- web applications

    Each request is a session (request mode, see
    [session modes](https://develop.sentry.dev/sdk/telemetry/sessions/#session-modes)):
    an error event captured during the request makes it errored, an exception
    the request died with (which the integrations capture as unhandled)
    `unhandled`, as the process went on; `crashed` only if the process died
    of it (e.g. under CGI, or a FastCGI loop without `eval`; see
    [terminal states](https://develop.sentry.dev/sdk/telemetry/sessions/#terminal-session-states)
    and [Sentry::Integration::DieHandler](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADieHandler)). Sessions are counted per minute,
    user (see ["set\_user"](#set_user)), release and environment and sent as
    `sessions` items once a minute, with every ["flush"](#flush) and at exit, like the
    periodic session flusher of
    [pre-aggregation](https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation).
    Where a sender process sends (PSGI servers and FastCGI loops, see
    ["background\_sender"](#background_sender)), each worker hands over the count of a request as
    it ends and the sender process counts on: it sends once a minute also while
    the worker waits for its next request, and when the worker ends, however it
    ends. Workers waiting in an event loop send once due: the daemons and
    preforking workers of [Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK) and [AnyEvent](https://metacpan.org/pod/AnyEvent)
    loops (Twiggy, see [Sentry::Integration::AnyEvent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AAnyEvent)). Elsewhere (mod\_perl,
    `background_sender => 0`) nothing runs while a worker waits for
    requests, as the SDK uses neither threads nor signals: it sends at the end
    of a request a minute or more after the first pending one, so an idle
    worker keeps its counts until its next request or its exit. A process
    ended by a signal it does not handle never reaches its exit and loses what
    it kept: Twiggy has no handler
    for `TERM`, the signal of systemd and `docker stop`, so give it one:

        # app.psgi; our: a "my" variable is gone once the file is loaded
        our $stop = AE::signal TERM => sub { exit };

    This works with every web integration: Plack (any PSGI server, preforking ones
    too), Mojolicious (its daemons, also prefork and
    hypnotoad), mod\_perl, FastCGI and CGI::Application under CGI.

- other programs

    Scripts, cron jobs, workers: the run of the program is one session
    (application mode), started by ["init"](#init) and ended at exit, as `exited`, as
    `unhandled` after an error captured as unhandled that the program survived
    (e.g. one of a [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) callback), or as `crashed` after an
    uncaught exception, which ends it at once; it counts the errors captured
    meanwhile. Its state is sent as `session` items: its start a minute
    after it began (by then a program serving requests has told so), and from
    then on with each event that changes it, and at exit (or by ["close"](#close)).
    The SDK has no timer: event loops send the start while they wait, else the next event or ["flush"](#flush) does. A
    crash goes with the event of the exception at once: both arrive, also if
    sending at exit fails. Sentry takes no update of a session that started
    more than five days before, so the session of a long-running program (a
    daemon, a queue worker) lasts at most a day: with the first event or
    event loop pass after that, it ends as `exited` and the program goes on
    in a new one. A child forked without `exec` does not end the session of
    its parent. A program that turns out to serve web requests sends no
    session of its own, only those of the requests: also the parent process of
    preforking servers, which serves none itself. Applications with
    [Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK) count as web applications from the start:
    their commands (hypnotoad hot deploys and stops, `routes`, `eval`, job
    queue workers) send no session.

Events at level `error` or `fatal` count as errors (an event without
level is one at `error`), also log records the logging integrations
capture as events, but messages (["capture\_message"](#capture_message)) never do, not even
with an exception; an exception at level `warning` does not count either
(see
[error counting](https://develop.sentry.dev/sdk/telemetry/sessions/#error-counting)).
Events dropped by ["ignore\_errors"](#ignore_errors), event processors or ["before\_send"](#before_send) do
not count, those dropped by rate limits do, and so do those dropped by
["sample\_rate"](#sample_rate), which runs after ["before\_send"](#before_send) (see
[session update filtering](https://develop.sentry.dev/sdk/telemetry/sessions/#session-update-filtering));
a crash sampling drops is sent without its event. One deviation on
purpose: a process that dies of an exception ends its session as
`crashed` even if a filter dropped the exception's event. The process is
gone whatever the filter says; dropping the event must not make the
release look healthier than it is. A program that is killed
(`kill -9`, `POSIX::_exit`) sends no end of its session (a start sent
before counts as healthy), nor does a request the integration never sees
the end of.

A session names its user by the `id` of ["set\_user"](#set_user), else the
`username`, else the `email` (as `did`), whatever ["send\_default\_pii"](#send_default_pii)
says; set an id to send no address there. Sentry hashes it before storing
it and computes the crash-free rate of users from it, for requests, too
(see
[pre-aggregation](https://develop.sentry.dev/sdk/telemetry/sessions/#pre-aggregation)).
The attributes of a session must not change once it was sent
([spec](https://develop.sentry.dev/sdk/telemetry/sessions/#attribute-immutability)):
a user set later ends the session of a program, which goes on in a new
one with that user from its next event or event loop pass.

Sessions are rate limited and counted in client reports as data category
`session`.

# CRON MONITORING

[Cron monitors](https://docs.sentry.io/product/crons/) tell when a job
did not run, failed, or ran too long. A job checks in when it starts
(`in_progress`) and when it ends (`ok` or `error`, with its duration),
see [check-ins](https://develop.sentry.dev/sdk/telemetry/check-ins/):

    # e.g. a script run by cron
    Sentry::SDK->monitor('nightly-report', sub { build_report() }, {
      schedule => { type => 'crontab', value => '0 2 * * *' },
      checkin_margin => 10, # minutes
      max_runtime => 60, # minutes
      timezone => 'Europe/Berlin',
    });

The monitor configuration is optional; with it, Sentry creates the
monitor of the slug, or updates it (upsert). Check-ins carry release,
environment and the trace of the code running (["DISTRIBUTED TRACING"](#distributed-tracing)),
pass no hooks (["before\_send"](#before_send) is for errors), and are rate limited and
counted in client reports as data category `monitor`.

# LOGS

["logger"](#logger) sends [logs](https://develop.sentry.dev/sdk/telemetry/logs/),
each linked to the trace and the active span, with attributes, and
searchable in Sentry's Logs view.
Calling it is the decision to send; the logging integrations send what the
application logs only with ["enable\_logs"](#enable_logs). ["before\_send\_log"](#before_send_log) filters and
changes them.

Logs are not sent one by one but in batches of up to 100, the most the
[spec](https://develop.sentry.dev/sdk/telemetry/logs/#buffering) allows
per envelope. A batch is sent when it is full, when the next log comes
["batch\_flush\_interval"](#batch_flush_interval) seconds (default 5) or more after the first of the
batch, at ["flush"](#flush) and ["close"](#close), and when the process exits. Servers
that wait for requests send it once due: Mojolicious' event loop checks
every few seconds, the sender process of FastCGI and PSGI workers (see
["SENDING"](#sending)) gets the logs of each request as it ends and batches those
of many requests. A killed process (e.g. by SIGKILL) loses its batch: a
Mojolicious worker the logs of up to one ["batch\_flush\_interval"](#batch_flush_interval), a
sender process those it holds, which the client reports count. Under other servers (CGI, mod\_perl without
["background\_sender"](#background_sender)) a request sends what it collected as it ends,
after the response, like events: nothing else would until the next
request. Without a thread there is no timer: a script that idles keeps
what it collected until one of these. A
forked child does not send what its parent collected. Batches take the
same way to Sentry as events (see ["SENDING"](#sending)); Sentry's rate limits for
logs apply, discarded logs are counted in the client reports.

# METRICS

["metrics"](#metrics) sends
[metric values](https://develop.sentry.dev/sdk/telemetry/metrics/):
counters, gauges and distributions, linked to the trace and the active
span like logs, and shown in Sentry's Metrics view. ["before\_send\_metric"](#before_send_metric)
filters and changes them. They are sent in batches of up to 100, the size
the [spec](https://develop.sentry.dev/sdk/telemetry/metrics/#buffering)
suggests, at the same times as logs (see ["LOGS"](#logs)); Sentry's rate limits
for metrics apply. [Sentry::Unit](https://metacpan.org/pod/Sentry%3A%3AUnit) has constants of the units Sentry
supports.

# FUNCTIONS

## init

    Sentry::SDK->init(\%options);

Initializes the SDK: creates the client from the options below and sets
up the integrations. Call it once, as early as possible: at the start of a
script, in the startup file of a server (before it forks its workers), or
let a framework plugin do it ([Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK),
[CGI::Application::Plugin::Sentry](https://metacpan.org/pod/CGI%3A%3AApplication%3A%3APlugin%3A%3ASentry), [Plack::Middleware::SentrySDK](https://metacpan.org/pod/Plack%3A%3AMiddleware%3A%3ASentrySDK)).
[Sentry::SDK::Manual](https://metacpan.org/pod/Sentry%3A%3ASDK%3A%3AManual) shows the setup for each kind of application.

Calling `init` again replaces the client; the previous one is flushed
and closed. The new client, its transport and integrations are built
before it replaces the one in effect: code running meanwhile (e.g. a
request) keeps using the previous client, and if `init` dies, that one
stays in effect. An integration whose setup dies is turned off for the
process, with a warning; the other integrations and the client work on.

Options not given are read from `SENTRY_*` environment variables where
noted (`SENTRY_DSN`, `SENTRY_RELEASE`, `SENTRY_ENVIRONMENT`,
`SENTRY_DIST`, `SENTRY_SERVER_NAME`, `SENTRY_SAMPLE_RATE`,
`SENTRY_TRACES_SAMPLE_RATE`, `SENTRY_MAX_BREADCRUMBS`,
`SENTRY_SEND_DEFAULT_PII`, `SENTRY_SEND_IN_TESTS`, `SENTRY_ENABLE_LOGS`;
`SENTRY_DEBUG` see
["debug"](#debug)), and validated
like options; empty ones count as unset. Variables missing from `%ENV`,
e.g. in a FastCGI request, whose parameters replace `%ENV`, are taken from
the environment of the process as it was when the SDK was loaded: deleting
one from `%ENV` does not unset it, setting it empty does.

Without a DSN, `init` says so in a CGI or FastCGI request (once per
process), under mod\_perl, and otherwise with ["debug"](#debug). An empty `dsn`
option turns the SDK off without that message.

`init` dies on invalid values, of options and of the `SENTRY_*`
variables it takes (those of options not given), naming each option or
variable, its value and what it takes, e.g. `Invalid option
max_request_body_size, 'never': not one of none, small, medium, always`: a
misconfigured SDK would run on as if configured. Unknown options are
ignored with a warning (once per process); with ["debug"](#debug), `init` dies on
them, so that a misspelled one is noticed while developing. The
[CGI::Application::Plugin::Sentry](https://metacpan.org/pod/CGI%3A%3AApplication%3A%3APlugin%3A%3ASentry), which initializes the SDK at the
first request, logs the error instead and serves the request without
Sentry. The client keeps the options it uses, see
["get\_options" in Sentry::Client](https://metacpan.org/pod/Sentry%3A%3AClient#get_options).

Options that turn something on or off take Perl's booleans (`1`, `0`,
`''`, `undef`, `!!1`, `!!0`), JSON booleans ([JSON::PP::Boolean](https://metacpan.org/pod/JSON%3A%3APP%3A%3ABoolean), as
configuration files decode them) and the words `true`, `t`, `yes`, `y`,
`on`, `false`, `f`, `no`, `n`, `off` (any case).
Other values, e.g. `"disabled"` or `2`,
are invalid: a string like `"false"` would otherwise be true.

The options by topic:

- Basics

    ["dsn"](#dsn), ["release"](#release), ["environment"](#environment), ["dist"](#dist), ["server\_name"](#server_name),
    ["debug"](#debug), ["auto\_session\_tracking"](#auto_session_tracking), ["send\_in\_tests"](#send_in_tests)

- Errors

    ["sample\_rate"](#sample_rate), ["before\_send"](#before_send), ["ignore\_errors"](#ignore_errors), ["attach\_stacktrace"](#attach_stacktrace),
    ["include\_source\_context"](#include_source_context), ["source\_context\_exclude"](#source_context_exclude),
    ["group\_by\_context\_line"](#group_by_context_line), ["include\_local\_variables"](#include_local_variables), ["project\_root"](#project_root),
    ["in\_app\_include, in\_app\_exclude"](#in_app_include-in_app_exclude), ["before\_breadcrumb"](#before_breadcrumb),
    ["max\_breadcrumbs"](#max_breadcrumbs), ["max\_attachment\_size"](#max_attachment_size), ["capture\_failed\_requests"](#capture_failed_requests),
    ["failed\_request\_status\_codes"](#failed_request_status_codes), ["failed\_request\_targets"](#failed_request_targets)

- Tracing

    ["traces\_sample\_rate"](#traces_sample_rate), ["traces\_sampler"](#traces_sampler), ["before\_send\_span"](#before_send_span),
    ["ignore\_spans"](#ignore_spans), ["trace\_health\_checks"](#trace_health_checks), ["trace\_ignore\_status\_codes"](#trace_ignore_status_codes),
    ["trace\_options\_requests"](#trace_options_requests), ["template\_span\_min\_duration\_ms"](#template_span_min_duration_ms),
    ["functions\_to\_trace"](#functions_to_trace),
    ["enable\_db\_query\_source, db\_query\_source\_threshold\_ms"](#enable_db_query_source-db_query_source_threshold_ms),
    ["enable\_http\_request\_source, http\_request\_source\_threshold\_ms"](#enable_http_request_source-http_request_source_threshold_ms),
    ["trace\_propagation\_targets"](#trace_propagation_targets), ["propagate\_traceparent"](#propagate_traceparent), ["org\_id"](#org_id),
    ["strict\_trace\_continuation"](#strict_trace_continuation),
    ["trust\_incoming\_sampling"](#trust_incoming_sampling), ["enable\_backpressure\_handling"](#enable_backpressure_handling)

- Logs and metrics

    ["enable\_logs"](#enable_logs), ["before\_send\_log"](#before_send_log), ["before\_send\_metric"](#before_send_metric),
    ["batch\_flush\_interval"](#batch_flush_interval), ["context\_tags"](#context_tags)

- User feedback

    ["before\_send\_feedback"](#before_send_feedback)

- Privacy

    ["send\_default\_pii"](#send_default_pii), ["denylist"](#denylist), ["pii\_denylist"](#pii_denylist), ["event\_scrubber"](#event_scrubber),
    ["max\_request\_body\_size"](#max_request_body_size), ["record\_sql\_params"](#record_sql_params)

- Limits of event data

    ["max\_value\_length"](#max_value_length), ["normalize\_depth and normalize\_max\_breadth"](#normalize_depth-and-normalize_max_breadth)

- Integrations

    ["integrations"](#integrations), ["default\_integrations"](#default_integrations), ["disabled\_integrations"](#disabled_integrations)

- Sending

    ["transport"](#transport), ["background\_sender"](#background_sender), ["http\_timeout"](#http_timeout),
    ["shutdown\_timeout"](#shutdown_timeout), ["transport\_queue\_size"](#transport_queue_size),
    ["transport\_compression\_level"](#transport_compression_level), ["send\_client\_reports"](#send_client_reports),
    ["http\_proxy, https\_proxy"](#http_proxy-https_proxy), ["ca\_certs"](#ca_certs)

### dsn

    Sentry::SDK->init({
      dsn => 'https://<key>@<org>.ingest.sentry.io/<project>',
    });

Where to send the events, as shown in the project's settings in Sentry
(_Client Keys (DSN)_). Defaults to the `SENTRY_DSN` environment variable.
Without a DSN (and without ["transport"](#transport)) the SDK captures and sends
nothing; an empty string turns it off on purpose, without a warning.

### send\_in\_tests

    Sentry::SDK->init({ dsn => ..., send_in_tests => 1 });

While tests run under a test harness (`prove` and `yath` set
`HARNESS_ACTIVE`), the SDK sends nothing to a DSN on another host, so that
a DSN in the environment of a developer or of CI does not fill a project
with the errors of tests: it is disabled, as without DSN
([disabled SDK](https://develop.sentry.dev/sdk/foundations/client/#concepts)),
and debug output says why. [Sentry::Test](https://metacpan.org/pod/Sentry%3A%3ATest), a ["transport"](#transport) of the test's
own and a DSN on `localhost` or a loopback address (as of
[Sentry::Test::Server](https://metacpan.org/pod/Sentry%3A%3ATest%3A%3AServer)) work as ever; tests that mock the HTTP transport
(or HTTP::Tiny) under a DSN of another host see nothing sent, and
`capture_*` return `undef`. Set to true, also with the environment
variable `SENTRY_SEND_IN_TESTS`, to send all the same, e.g. from
end-to-end tests to a Sentry of their own or to a mock: the SDK then acts
as deployed, and also detects the ["release"](#release).

### release

The version of the application, e.g. a version number or a commit id, so
that Sentry can tell in which release an error appeared and when it was
fixed. Defaults to the `SENTRY_RELEASE` environment variable, else to
what the deployment tells: with ["project\_root"](#project_root) given (as by
[Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK)), the first line of its `REVISION` file
(as Capistrano writes it), else the commit checked out in its `.git`
(read from git's files, without running git); else the commit CI systems
and platforms set in `CI_COMMIT_SHA`, `GITHUB_SHA`, `SOURCE_VERSION` or
`HEROKU_SLUG_COMMIT` (commit ids only). The files are read once per
process and `project_root`: a worker keeps the release of the code it
loaded when a deploy switches the directory. Debug output says where the
release came from, or why a source was passed over. Under a test harness
none is detected (see ["send\_in\_tests"](#send_in_tests)): events of tests stay the same in
a checkout and in CI. With a release, ["RELEASE HEALTH"](#release-health) sessions are
sent; an empty `release` sets none and detects none. Sentry strips
releases with control characters (e.g. newlines, tabs), slashes or
backslashes, longer than 200 bytes of UTF-8, or named `.`, `..` or
`latest` from events (see
[sentry-release-parser](https://github.com/getsentry/sentry-release-parser)):
init dies on such a `release` or `SENTRY_RELEASE`.

### environment

A name such as `production` or `staging`, to tell events of the same
release in different deployments apart. Defaults to the
`SENTRY_ENVIRONMENT` environment variable, else `production`. Sentry
strips environments with control characters, slashes or backslashes,
longer than 64 bytes of UTF-8, or named `.`, `..` or `None` (in any
case) from events: init dies on such an `environment` or
`SENTRY_ENVIRONMENT`.

### dist

The distribution of the release, e.g. a build number, for releases that
are built more than once. Defaults to the `SENTRY_DIST` environment
variable, else unset.

### auto\_session\_tracking

Whether the SDK sends sessions for ["RELEASE HEALTH"](#release-health) on its own, of the
program and of each web request ([auto session
tracking](https://develop.sentry.dev/sdk/telemetry/sessions/#auto-session-tracking)).
Default: 1. Sessions need a ["release"](#release).

### traces\_sample\_rate

    Sentry::SDK->init({ traces_sample_rate => 0.2 });

A number between 0 and 1: the share of root spans (with their children)
that is sent (0.2: one in five). Setting it, or ["traces\_sampler"](#traces_sampler),
enables tracing (see ["TRACING"](#tracing)); unset, no span is sent, but traces are
still passed on (see ["DISTRIBUTED TRACING"](#distributed-tracing)). Defaults to the
`SENTRY_TRACES_SAMPLE_RATE` environment variable. A root span continuing
an incoming trace follows the caller's decision instead.

### functions\_to\_trace

    Sentry::SDK->init({
      functions_to_trace => [
        { qualified_name => 'My::Report::render' },
        { qualified_name => 'My::Mailer::send', op => 'mail.send' },
      ],
    });

Functions to record a span for whenever they are called while a span is
active: `qualified_name`, and
optionally the `op` (default `function`) and `description` (default the
qualified name) of the span. The span is the active one during the call,
so spans of what the function does nest in it. Functions are wrapped at
`init`, or once their package is loaded as a module; code references
taken before `init` and packages defined later in files of another name
are not traced, so call `init` early (see
[Sentry::Integration::FunctionsToTrace](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AFunctionsToTrace)).

### traces\_sampler

    Sentry::SDK->init({
      traces_sample_rate => 0.1,
      traces_sampler => sub ($context) {
        return 0 if ($context->{'url.full'} // '') =~ m{/health\z};
        return $context->{default_sample_rate};
      },
    });

Decides per root span with which rate it is sampled, and enables tracing
([tracesSampler](https://develop.sentry.dev/sdk/telemetry/spans/#tracessampler)).
Called with the [sampling
context](https://develop.sentry.dev/sdk/telemetry/traces/#sampling-context):
the attributes the root span starts with (e.g. `sentry.op`),
`transaction_context` (`name`, `op`, `source`, `origin`, `data`
(those attributes), `trace_id`, `parent_span_id` of an incoming trace and
`parent_sampled`), `parent_sampled` (the decision of an incoming trace, 1
or 0, if any), `parent_sample_rate` (the rate the incoming trace was
sampled with, from its `baggage`, if any), `default_sample_rate` (the
rate the SDK would take without sampler, see below) and, for a request the
framework integrations serve, the request: the scrubbed attributes its root
span starts with (see ["TRACING"](#tracing)), and over them the request unscrubbed,
which stays in the process: `url.full` (without query string),
`url.query`, `http.request.method` and `http.request.header.<name>`
of every header (lowercase names, lists of strings). This is where requests
are dropped by headers the root span does not carry, or by their unscrubbed
values; ["ignore\_spans"](#ignore_spans) drops them by the attributes the root span starts
with.

Returns a rate from 0 to 1. Anything else samples nothing with a warning:
`undef`, strings, and booleans (JSON booleans and Perl's false `''`;
Perl's true is the number 1): the spec deprecates booleans for removal
([traces](https://develop.sentry.dev/sdk/telemetry/traces/#tracessampler))
and requires a float
([spans](https://develop.sentry.dev/sdk/telemetry/spans/#tracessampler)).
An error of the callback samples nothing, too. These count as
`sample_rate`, an error as `callback_error`, in the client reports. Takes precedence over the
decision of an incoming trace and ["traces\_sample\_rate"](#traces_sample_rate): a sampler that
only drops some requests returns `default_sample_rate` for the others.
Its rate and decision go into the dynamic sampling
context of the trace, also into an incoming one. That deviates on purpose
from
[freezing](https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#freezing-dsc),
which passes an incoming context on as it is: then its `sampled` could
contradict `sample_rand` and the rate, which
[footnote 4](https://develop.sentry.dev/sdk/foundations/trace-propagation/dynamic-sampling-context/#dsc-specification)
forbids (`sample_rand < sample_rate` if and only if sampled).

`default_sample_rate` is what the SDK takes without sampler: with a
decision of an incoming trace, the rate the caller sampled with (else 1
for sampled, 0 for not), otherwise ["traces\_sample\_rate"](#traces_sample_rate), otherwise 0.
Returned unchanged, the SDK decides as without sampler: it inherits the
caller's decision fully, so that traces across services stay complete,
also under backpressure, and leaves the incoming dynamic sampling context
as it is (see
[sampling](https://develop.sentry.dev/sdk/telemetry/traces/#sampling):
the sampler may keep the parent's decision). Any other rate is lowered
under backpressure (see ["enable\_backpressure\_handling"](#enable_backpressure_handling)).

### enable\_backpressure\_handling

    Sentry::SDK->init({ enable_backpressure_handling => 0 });

While the transport is unhealthy, traces are sampled less, as
[backpressure](https://develop.sentry.dev/sdk/telemetry/traces/backpressure/)
describes: with the first root span and then at most every 10 seconds, when
a root span starts, the SDK checks whether Sentry rate-limits spans or
everything (not a limit of other categories such as logs, which would
sample traces down that Sentry still takes), sending is suspended after
network errors (see ["SENDING"](#sending)), or envelopes pile up: the sender process
has ["transport\_queue\_size"](#transport_queue_size) of them waiting or its socket takes no more,
or [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) has as many requests pending as it takes. Each check
that finds one of these halves the sample rate once more, down to 1/1024 of
it; the first check that finds none restores it. The rate of
["traces\_sample\_rate"](#traces_sample_rate) and of ["traces\_sampler"](#traces_sampler) is lowered alike; the
dynamic sampling context carries the lowered rate, also an incoming one. An
incoming trace's decision is followed as it is (also by a
["traces\_sampler"](#traces_sampler) returning `default_sample_rate`), as [the
spec](https://develop.sentry.dev/sdk/foundations/trace-propagation/#propagated-random-value)
demands: incoming decisions are fully inherited. Root spans dropped that
way, which the rate alone would have kept, are counted as `backpressure`
in the client reports (see ["send\_client\_reports"](#send_client_reports)). Each process, also
each worker a server forks, judges its own transport. Enabled by default; 0
samples as configured whatever the state of the transport. Custom
transports report their health with ["is\_healthy" in Sentry::Transport](https://metacpan.org/pod/Sentry%3A%3ATransport#is_healthy).

### send\_default\_pii

Set to a true value to send personal data with request data: cookies
(those with sensitive names filtered; the `Cookie` and `Set-Cookie`
headers, which hold them all, are always filtered),
forwarding headers with client IPs, the headers with
which authenticating proxies pass on the user (e.g. `X-Forwarded-User`,
`X-Amzn-Oidc-Data`) and `REMOTE_ADDR`; the ids and tokens in the keys
of cache and Redis spans and breadcrumbs (e.g. session ids) and the
tokens in the paths of outgoing requests (e.g. of a password reset link)
and mail addresses in the paths of incoming and outgoing requests,
which are `*` without (in span and transaction names always); query
values that are mail addresses, `[Filtered]` without; and the queries of database spans and breadcrumbs as they are, in
`db.query.text` (SQL with its literals, MongoDB commands and LDAP filters
with their values), parameterized without. Span names never hold them,
as server-side scrubbing does not read names. Disabled by default. Credentials (authorization headers, and
parameters, headers or cookies whose names contain e.g. `password`,
`secret`, `token`, `key` or `session`, see [Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber))
are always replaced by `[Filtered]`. Of the
process environment only `SERVER_NAME` and `SERVER_PORT` (and
`REMOTE_ADDR` with this option) are sent. Sessions name their user
regardless of this option, by id, username or email address, as their
distinct id (`did` of the
[sessions spec](https://develop.sentry.dev/sdk/telemetry/sessions/#session-update-payload),
see ["RELEASE HEALTH"](#release-health)).

Defaults to the `SENTRY_SEND_DEFAULT_PII` environment variable, which takes
the words `true`, `t`, `yes`, `y`, `on` or `1` and
`false`, `f`, `no`, `n`, `off` or `0` (any case); other values make
`init` die, unless the option is given. So one application of a
host can send personal data without changing its code.

### denylist

    Sentry::SDK->init({ denylist => ['customer_id', qr/\Ainternal-/i] });

Further names of parameters, headers, cookies and keys whose values are
always replaced by `[Filtered]`, in addition to the built-in list (see
[Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber)), in what the SDK collects, where it collects it:
the request data, the data and messages of its breadcrumbs, the attributes
of its spans, what its logging integrations log, and the variables of
stack traces. Not in what the application sets: the user, `extra`,
contexts, tags, its own breadcrumbs, span attributes, messages, logs and
metrics are sent as they are set, as the spec demands
([user-set data](https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing));
use ["before\_send"](#before_send), ["before\_send\_span"](#before_send_span), ["before\_breadcrumb"](#before_breadcrumb),
["before\_send\_log"](#before_send_log) or ["before\_send\_metric"](#before_send_metric) to filter them. Strings match
names equal to them apart from case and
separators, regexes are matched against the name. The session cookie of
[Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK), whatever its name, is filtered
automatically in what the SDK collects of its requests.

Lists of named arguments (`(user => 'jane', password => '...')`) are
scrubbed like hashes. Values are inspected for a few forms of credentials
only (see ["text" in Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber#text)): in the strings of the data
scrubbed by name, in the message of the events and breadcrumbs of the
integrations (e.g. what [Mojo::Log](https://metacpan.org/pod/Mojo%3A%3ALog) or [Log::Log4perl](https://metacpan.org/pod/Log%3A%3ALog4perl) logged) and in the
body of their logs, URLs lose user info and the values of sensitive query
and fragment parameters, and bearer tokens, basic credentials, passwords of
DBI data sources and private keys become `[Filtered]`. Anything else is
sent as it is: a password in a message, the value of an exception, the
description of a span, tags and contexts, a token in free text, a credit
card number under a harmless key. The spec leaves such content rules to
[server-side scrubbing](https://develop.sentry.dev/sdk/foundations/data-scrubbing/#server-side-scrubbing):
configure Sentry's server-side data scrubbing (the _Security & Privacy_
settings of the project, or rules of a Relay of your own) as the safety net
for values.

### pii\_denylist

    Sentry::SDK->init({ pii_denylist => ['birth_date', qr/\Aphone/i] });

Names of personal data, matched like those of ["denylist"](#denylist) and filtered
in the same places, in what the SDK collects, but only without
["send\_default\_pii"](#send_default_pii); with it they are sent. Empty by default: the keys
`ip_address` and `remote_addr`, the client IP headers (e.g.
`X-Forwarded-For`, `X-Real-IP`) and the proxy user headers are built in
already (see [Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber)).
What the application sets is sent as it is set, whatever
["send\_default\_pii"](#send_default_pii) says: the user of ["set\_user"](#set_user) (e.g. its
`username`, `email` or `ip_address`, also in the attributes of logs and
metrics), [set\_extra](#set_extra-set_extras), ["set\_context"](#set_context), tags
and attributes.

### event\_scrubber

    Sentry::SDK->init({
      event_scrubber => Sentry::DataScrubber->new(denylist => ['customer_id']),
    });

What scrubs the variables of stack trace frames of events before
["before\_send"](#before_send): an object with an `event` method (see
["event" in Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber#event)), which gets the event and returns the
scrubbed copy. Defaults to a [Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber) with ["denylist"](#denylist),
["send\_default\_pii"](#send_default_pii) and ["max\_request\_body\_size"](#max_request_body_size). A false value other
than `undef` (e.g. `0`) turns this scrubbing off. What the SDK collects
otherwise (request data, breadcrumbs, span attributes, logged messages) is
scrubbed when it collects it, by those options, whatever this one is.

### max\_request\_body\_size

How much of a request body (form parameters, JSON) to send: `none`, `small`
(up to 1000 bytes), `medium` (up to 10000 bytes, default) or `always`,
the values of the
[spec](https://develop.sentry.dev/sdk/foundations/client/configuration/#request-body-size).
Bodies above the limit are left out entirely. It limits the GraphQL response
[Sentry::Integration::GraphQLClient](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AGraphQLClient) sends with ["send\_default\_pii"](#send_default_pii) as
well.

### record\_sql\_params

Set to a true value to record the bind values of SQL statements in
breadcrumbs and spans of the DBI integration. Disabled by default, as bind
values may contain credentials or personal data. Useful while debugging an
issue.

### enable\_db\_query\_source, db\_query\_source\_threshold\_ms

    Sentry::SDK->init({ db_query_source_threshold_ms => 50 });

As the [tracing
options](https://develop.sentry.dev/sdk/telemetry/traces/#enabledbquerysource)
of these names describe: spans of database queries taking longer than
`db_query_source_threshold_ms` (default 100) name the code of the
application that ran them, the innermost frame of application code (see
["in\_app\_include, in\_app\_exclude"](#in_app_include-in_app_exclude)), as `code.file.path`,
`code.line.number` and `code.function.name` (fully qualified). Sentry's
Queries insight shows it with the query. Enabled by default; set
`enable_db_query_source` to 0 to disable it.

### enable\_http\_request\_source, http\_request\_source\_threshold\_ms

    Sentry::SDK->init({ http_request_source_threshold_ms => 500 });

As the [tracing
options](https://develop.sentry.dev/sdk/telemetry/traces/#enablehttprequestsource)
of these names describe: spans of outgoing HTTP requests whose response
took longer than `http_request_source_threshold_ms` (default 100) name the
code of the application that sent them, like
["enable\_db\_query\_source, db\_query\_source\_threshold\_ms"](#enable_db_query_source-db_query_source_threshold_ms): the innermost
frame of application code where the request started, also for clients
whose response arrives in an event loop ([Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent),
[AnyEvent::HTTP](https://metacpan.org/pod/AnyEvent%3A%3AHTTP)), as `code.file.path`, `code.line.number` and
`code.function.name` (fully qualified). Enabled by default; set
`enable_http_request_source` to 0 to disable it.

### trace\_propagation\_targets

    Sentry::SDK->init({
      trace_propagation_targets => ['api.example.com', qr{^https://internal\.}],
    });

The outgoing HTTP integrations add the `sentry-trace` and `baggage`
headers to requests, so that the receiving service can continue the trace
(see ["DISTRIBUTED TRACING"](#distributed-tracing)). This option limits them to URLs matching
one of the given targets, as
[the spec](https://develop.sentry.dev/sdk/foundations/trace-propagation/#tracepropagationtargets)
says: a string matches URLs containing it (case-sensitive), a regex
matches URLs it matches. An empty list (`[]`) sends the headers
nowhere.

By default the headers are added to all requests:
third-party services the application calls (payment providers, public
APIs) get them, too. They hold the trace id, the span id and the sampling
decision, and in `baggage` the release, environment, organization id,
public key of the DSN, name of the root span (unless made from a URL) and
sampling values of the service that started the trace; nothing about the
user or the request.

A string is matched anywhere in the URL: `api.example.com` also matches
`https://elsewhere.example/?next=api.example.com` and
`https://api.example.com.elsewhere.example/`, which hands the trace to a
third party. To keep it to your own services, list them as regexes
anchored at scheme and host:

    Sentry::SDK->init({
      trace_propagation_targets => [
        qr{\Ahttps://(?:[\w-]+\.)*example\.com(?::\d+)?(?:[/?#]|\z)},
      ],
    });

This matches `https://example.com/` and `https://api.example.com:8443/x`,
not `https://example.com.elsewhere.example/`,
`https://example.com@elsewhere.example/` or
`https://elsewhere.example/?example.com`.

### propagate\_traceparent

    Sentry::SDK->init({ propagate_traceparent => 1 });

Also add the W3C Trace Context header `traceparent` to outgoing requests,
where the `sentry-trace` header goes (see ["trace\_propagation\_targets"](#trace_propagation_targets)),
so that services traced with OpenTelemetry continue the trace (see
[propagateTraceparent](https://develop.sentry.dev/sdk/foundations/trace-propagation/#spec-propagate-traceparent)).
Its flags are `01` for a sampled trace, `00` otherwise. Disabled by
default, as the spec says.

### org\_id

    Sentry::SDK->init({ org_id => '1234' });

The id of the Sentry organization. It defaults to the one in the host of
a DSN of sentry.io (`o1234.ingest.sentry.io`); set it for a
self-hosted Sentry and when events go through a local Relay, whose DSN
has no organization in its host. Incoming traces of another organization
are not continued, as their ids and sampling decision mean nothing to
this one.

### strict\_trace\_continuation

    Sentry::SDK->init({ strict_trace_continuation => 1 });

Also not continue incoming traces whose organization is unknown, or with
an organization when this SDK knows none. Disabled by default.

### trust\_incoming\_sampling

    Sentry::SDK->init({ trust_incoming_sampling => 0 });

Whether a continued trace keeps the sampling of the caller: its decision
(the `-1` or `-0` of `sentry-trace`), its random number
(`sentry-sample_rand`) and the rest of its dynamic sampling context in
`baggage`. Enabled by default, as the
[spec](https://develop.sentry.dev/sdk/telemetry/traces/) wants. Anyone
can send these headers, though: a client of a public service could have
every one of its requests sampled, with `-1` or with a `sample_rand`
near 0, which also passes a ["traces\_sampler"](#traces_sampler) that ignores
`parent_sampled`, as the spec suggests for this. Disabled, the service
still continues the trace (its id and parent span), but samples like the
head of the trace: with its own random number and ["traces\_sample\_rate"](#traces_sample_rate)
or ["traces\_sampler"](#traces_sampler), which get no `parent_sampled` or
`parent_sample_rate` (and a `default_sample_rate` of
["traces\_sample\_rate"](#traces_sample_rate)), and passes on a
dynamic sampling context of its own. Unlike ["org\_id"](#org_id) and
["strict\_trace\_continuation"](#strict_trace_continuation), which decide whether a trace is continued
at all, this decides only its sampling. The spec has no such option.

### project\_root

    Sentry::SDK->init({ project_root => '/srv/my-app' });

The application's directory: stack trace frames of files below it are
application code, and their file names are sent relative to it. A file
counts as below it also if only their real paths say so (symbolic links
resolved, once per directory). Defaults to the working directory at
`init`; when [Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK) initializes the SDK, to
the application's home. Below the root directory `/`, the working
directory of many daemons, every file is, and names stay absolute. Given,
it is also where the ["release"](#release) is detected.

### http\_proxy, https\_proxy

    Sentry::SDK->init({ https_proxy => 'http://proxy.example.com:3128' });

The HTTP proxy to send through ([HTTP
proxy](https://develop.sentry.dev/sdk/foundations/transport/#http-proxy)):
an https DSN uses `https_proxy`, else `http_proxy`; a plain http DSN uses
`http_proxy`. An empty string means no proxy. Unset, the proxy comes from
the environment of the DSN's scheme: `https_proxy` or `HTTPS_PROXY`,
`http_proxy` or `HTTP_PROXY`, then `all_proxy` or `ALL_PROXY`, unless
`no_proxy` or `NO_PROXY` lists the Sentry host. In CGI requests clients
can set `HTTP_PROXY`, so `CGI_HTTP_PROXY` takes its place, as in
[HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny); on Windows, whose environment ignores case, also that of
`http_proxy`. Only `http://` proxies are supported; others are ignored
with a warning.

### ca\_certs

    Sentry::SDK->init({ ca_certs => '/etc/ssl/my-ca.pem' });

A file of the certificates to trust for an https DSN, e.g. of the
certificate authority of a self-hosted Sentry. Defaults to the certificates
[IO::Socket::SSL](https://metacpan.org/pod/IO%3A%3ASocket%3A%3ASSL) uses: `SSL_CERT_FILE` or `SSL_CERT_DIR`, else those of
OpenSSL, else [Mozilla::CA](https://metacpan.org/pod/Mozilla%3A%3ACA). If that is only a directory, sending without
a running [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) (with [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny)) also trusts a bundle file:
Mozilla::CA or the system's. Certificates are always verified.

### http\_timeout

    Sentry::SDK->init({ http_timeout => 1 });

The seconds an event may take to be sent where the application waits for it
(with [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny), see ["flush"](#flush)), from connecting through the TLS
handshake to the response: default 2. Name resolution is not limited:
looking up the DSN's host takes as long as the system's resolver lets it
(with glibc's defaults up to 5 seconds per name server and attempt, see
`timeout` and `attempts` in [resolv.conf(5)](http://man.he.net/man5/resolv.conf)), as [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny) asks it
without timeout, and a timeout of its own would take a signal or a process
per request. Workers with a sender process (see ["SENDING"](#sending)) wait for it at
most ["shutdown\_timeout"](#shutdown_timeout) at exit; elsewhere a reliable resolver, a short
resolver timeout or an IP address in the DSN keep a failing DNS from
holding the application. Where the application waits for a request, its
retries (see ["SENDING"](#sending)) stay within this time as well, but for name
resolution; in a sender process, each attempt gets this time, within the
30 seconds all its retries take. A request taking longer counts as
failed, and after repeated failures the SDK drops events for a
while (see ["SENDING"](#sending)) instead of letting an unreachable Sentry slow down
every request. A slow but successful response is no failure. Requests in
the background of [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) get generous timeouts instead (10 seconds
to connect, 30 for the response), since a handler blocking the loop for a
while must not make them fail.

### transport\_compression\_level

    Sentry::SDK->init({ transport_compression_level => 0 });

Envelopes of 30 KB or more are sent gzip-compressed
(`Content-Encoding: gzip`) with this level, from 1 (fastest) to 9
(smallest); the default is zlib's 6. Smaller ones, the usual events, are
sent as they are: Sentry mostly runs close to the
applications, where compressing them would cost CPU time for nothing. 0
sends every envelope uncompressed.

### send\_client\_reports

    Sentry::SDK->init({ send_client_reports => 0 });

The SDK tells Sentry how many events and spans it dropped and
why (sampling, ["before\_send"](#before_send), rate limits, network errors, full queues
and others; see
[client reports](https://develop.sentry.dev/sdk/telemetry/client-reports/)),
so that Sentry's statistics show them. The counts travel with the next
envelope, later ones at most every 30 seconds, and on their own on
["flush"](#flush) and ["close"](#close) if no envelope took them along: as the
[spec recommends](https://develop.sentry.dev/sdk/telemetry/client-reports/#sdk-recommendations),
a short-lived process such as a CGI script sends no envelope of its own
for them. A report in an envelope Sentry rejected (also with `429`) or
that failed on the way is sent again with the next one. At most 4 KiB go
in a report, as the spec of their envelope item says; what does not fit
follows with the next one. They are counted per DSN, shared by the
clients of a process that use the same DSN. Enabled by default; set to 0
to send none, which also stops counting.

### shutdown\_timeout

    Sentry::SDK->init({ shutdown_timeout => 5 });

The seconds the SDK waits at exit (and by default in ["flush"](#flush) and
["close"](#close)) for pending events to be sent, default 2. 0
does not wait; what is pending then is lost, with a warning.

### transport\_queue\_size

The number of events waiting for the sender process, or held back during a
request without one (see ["SENDING"](#sending)), default 100. Further events are
dropped and counted as `queue_overflow`.
Logs travel 100 to an envelope; of them, fewer than 1000 wait in all
(buffered, held back, handed to the sender process or on their way in
the background of [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop)), as
[the log spec](https://develop.sentry.dev/sdk/telemetry/logs/#buffering)
demands, further ones are dropped as `buffer_overflow`.

### background\_sender

    Sentry::SDK->init({ background_sender => 0 });

Whether a process serving many requests hands its events to a sender
process of its own instead of waiting for Sentry (see
["SENDING"](#sending)). Unset (the default), it does under PSGI servers
and FastCGI loops; 1 also under mod\_perl, and in the daemons of Mojolicious
when their event loop cannot send. 0 sends every event in the process
that captured it.

### server\_name

The name of the host, sent with every event. Defaults to the
`SENTRY_SERVER_NAME` environment variable, else the host name (e.g. to
name a container after its service instead of its random host name).

### sample\_rate

A number between 0 and 1: the share of error and message events that is
sent. Defaults to the `SENTRY_SAMPLE_RATE` environment variable, else 1
(all). Spans are sampled with
["traces\_sample\_rate"](#traces_sample_rate). As the
[spec](https://develop.sentry.dev/sdk/foundations/client/#event-pipeline)
orders it, sampling comes last, after the event processors,
["ignore\_errors"](#ignore_errors) and ["before\_send"](#before_send): an error they drop never counts for
the session (see ["RELEASE HEALTH"](#release-health)), one sampling drops does. Sampling
saves sending, not the work on the event before it.

### in\_app\_include, in\_app\_exclude

    Sentry::SDK->init({
      in_app_include => ['My::Shared'],
      in_app_exclude => ['My::App::Vendored'],
    });

Stack trace frames are marked as application code (`in_app`) if their file
lies below ["project\_root"](#project_root) and not in a library directory (perl's own, CPAN,
local::lib or Carton's `local/lib/perl5`). These options override that for
the given module name prefixes: `My::Shared` matches `My::Shared` and
`My::Shared::Util`, but not `My::SharedUtil`. `in_app_include` takes
precedence. Frames of templates (whose module is the template's name, e.g.
`shop/index.tt`) are application code wherever the template's file lies,
also outside of ["project\_root"](#project_root) (e.g. a template directory apart from
the code), but in a library directory (templates shipped with a module).
These options override that, taking a template by its whole name only.

### before\_send

    Sentry::SDK->init({
      before_send => sub ($event, $hint) {
        # discard event we don't care about
        if (ref($hint->{original_exception}) eq 'My::Ignorable::Exception') {
          return undef;
        }

        # add a custom tag otherwise
        $event->{tags}{foo} = 'bar';

        return $event;
      },
    });

Called for error and message events immediately before they are sent, so
it's the final place where you can edit their data. Return the (modified)
event, or `undef` to drop it. For exceptions,
`$hint->{original_exception}` holds the captured exception as it was
thrown, also where the event reports what it wraps (see
["capture\_exception"](#capture_exception): a [Mojo::Exception](https://metacpan.org/pod/Mojo%3A%3AException) Mojolicious made of a string,
CGI::Application's message around a callback's exception);
["ignore\_errors"](#ignore_errors) goes by what the event reports. The event is plain data
as Sentry's protocol defines it, stack traces included
(`$event->{exception}{values}[-1]{stacktrace}{frames}`, each frame a
hash with `filename`, `lineno`, `function`, `vars` ...); so it is for
event processors of scopes.

### before\_send\_span

    Sentry::SDK->init({
      before_send_span => sub ($span, $hint) {
        $span->{name} =~ s/\d+/N/g;
        delete $span->{attributes}{'db.query.text'};
        return $span;
      },
    });

Called for each span once it has ended, before it is buffered for
sending
([beforeSendSpan](https://develop.sentry.dev/sdk/telemetry/spans/#beforesendspan)). Gets a
copy of the span as sent (`name`, `trace_id`, `span_id`,
`parent_span_id`, `is_segment`, `status`, `start_timestamp`,
`end_timestamp`, `links` and `attributes`, a hash of plain values,
those the integrations collected scrubbed (see ["denylist"](#denylist))); the hint is empty. Of the span
returned, the SDK takes `name`, `attributes` and `status` (`ok` or
`error`); changes to other fields are ignored. It cannot drop a span: use ["ignore\_spans"](#ignore_spans), which
decides before the span starts, or ["traces\_sampler"](#traces_sampler). A callback that
dies or returns no hash leaves the span as it was, with a warning.
Event processors and ["before\_send"](#before_send) do not get spans.

### before\_send\_feedback

    Sentry::SDK->init({
      before_send_feedback => sub ($event, $hint) {
        delete $event->{contexts}{feedback}{contact_email};
        return $event;
      },
    });

Like ["before\_send"](#before_send), but for feedback (["capture\_feedback"](#capture_feedback)), which
`before_send` does not get.

### before\_send\_log

    Sentry::SDK->init({
      before_send_log => sub ($log, $hint) {
        return undef if $log->{level} eq 'debug';
        $log->{attributes}{tenant} = My::App->tenant;
        return $log;
      },
    });

Called for each log (see ["LOGS"](#logs)) before it is buffered for
sending: return the (modified) log, or `undef` to drop it. The log has the
fields `timestamp`, `level` (`trace`, `debug`, `info`, `warn`,
`error`, `fatal`), `severity_number`, `body`, `trace_id`, `span_id`
(while a span is active) and `attributes`, a hash of the values as
they were set, also those of the scopes (a value with its unit as a hash
of `value` and `unit`). Logs of the application are not scrubbed, those
of the logging integrations were when they were logged (see
["denylist"](#denylist)). The hint is empty.

### before\_send\_metric

Like ["before\_send\_log"](#before_send_log), for metric values: they have the fields
`timestamp`, `type` (`counter`, `gauge`, `distribution`), `name`,
`value`, `unit` (if given), `trace_id`, `span_id` and `attributes`.

### ignore\_errors

    Sentry::SDK->init({
      ignore_errors => ['My::NotFound', qr/^Client closed connection/],
    });

Exceptions to drop: a string is a class name, matching exceptions of that
class and its subclasses, or the full type the event reports (e.g.
`HASH`, `Error`, `DBI::Error[40001]` or
`DBIx::Class::Exception[40001]`); a regex is matched against the exception's
value (see ["capture\_exception"](#capture_exception)) and its message as thrown, with the place
perl appends. Applied to the event as the event processors left it,
before ["before\_send"](#before_send).

### ignore\_spans

    Sentry::SDK->init({
      ignore_spans => [
        '/health',
        qr{^GET /static/},
        { name => qr/^SELECT/, attributes => { 'db.system.name' => 'sqlite' } },
      ],
    });

Spans not to record, decided when they start (see
[ignoreSpans](https://develop.sentry.dev/sdk/telemetry/spans/#ignorespans)):
a string matches names containing it, a regex names it matches, and a
hash with `name` and/or `attributes` spans matching all of them. In
`attributes`, strings and regexes match string values like names;
other values must be equal with the type they are sent with (`42`
matches the number 42, not the string `"42"`), lists element by
element, strings in them exactly (`['GET']` does not match
`['GET /']`), without regexes. `init` dies on patterns that would match no span or
every one: a regex in a list, `undef`, a hash or an object as value, an
empty string. An ignored span is a [Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan): an ignored
root span drops its whole unit of work and passes on a negative sampling
decision, so that the services it calls do not record the trace either;
an ignored child makes its children children of its parent. Each is counted as `ignored` in the
client reports.

A request's root span renamed to its route once a framework knows it
(e.g. a Mojolicious route, or the route resolver of
[Sentry::Integration::CGIApplication](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ACGIApplication) under a server integration) is
matched again with its new name: if a pattern matches, it is dropped with
the spans it has so far, also counted as `ignored`, and passes on a
negative sampling decision for the rest of the request. Spans already sent and requests
made before are beyond recall.

### trace\_ignore\_status\_codes

    Sentry::SDK->init({ trace_ignore_status_codes => [404, [301, 303]] });

HTTP status codes, and inclusive ranges of them as `[from, to]`, of
requests whose spans are not sent (see
[traceIgnoreStatusCodes](https://develop.sentry.dev/sdk/telemetry/traces/#traceignorestatuscodes)):
once the response status of a request served by a framework or server
integration is known, its root span and the spans waiting with it are
dropped, which the debug log tells and the client reports count as
`event_processor`. Spans sent before, e.g. after
["batch\_flush\_interval"](#batch_flush_interval), and the decision passed on to the services
called are beyond recall. Empty by default, as the spec requires for an
option introduced in a minor release; the spec recommends
`[[301, 303], [305, 399], [401, 404]]` for most frameworks, which scanning
bots fill with requests of no use for debugging.

### trace\_health\_checks

    Sentry::SDK->init({ trace_health_checks => 1 });

Whether root spans named like health checks are recorded; off by
default. The names are those Sentry's inbound filter for health checks
matches (where a project enables it), which dynamic sampling
deprioritizes as well (see
[Deprioritize Health Checks](https://develop.sentry.dev/application-architecture/dynamic-sampling/biases/#deprioritize-health-checks)):
matched as a whole and ignoring case by the patterns `*healthcheck*`,
`*health-check*`, `*heartbeat*`, `*/health`, `*/healthy`,
`*/healthz`, `*/health_check`, `*/_health`, `*/[_health]`,
`*/live`, `*/livez`, `*/ready`, `*/readyz`, `*/ping`, `*/up`
(each also with a trailing `/`), `*/actuator/health` and
`*/manage/health` (also with a path after them), e.g. `GET /healthz` or
`GET /api/ping/`. Such root spans are ignored like those of
["ignore\_spans"](#ignore_spans), as they start and when a request is renamed to its
route: nothing in them is recorded, they pass on a negative sampling
decision and count as `ignored` in the client reports. Errors are
captured as in any other request. A request is matched by its path as
it starts, so that the services it calls are told: one a route names
otherwise is dropped as well (`GET /sign/up`, even as `GET
/sign/:step`).

### trace\_options\_requests

    Sentry::SDK->init({ trace_options_requests => 1 });

Whether requests of method `OPTIONS` (e.g. CORS preflight requests) get
a root span; off by default (see
[traceOptionsRequests](https://develop.sentry.dev/sdk/telemetry/traces/#traceoptionsrequests)).
Without one, nothing in such a request is recorded or counted as
discarded; errors are captured as in any other request, and outgoing
requests pass on the caller's sampling decision, if any, else leave it to
the services they call.

### template\_span\_min\_duration\_ms

    Sentry::SDK->init({ template_span_min_duration_ms => 5 });

Templates included by another (e.g. `INCLUDE` of Template Toolkit,
`include` of Mojolicious, or templates rendered by code a template calls)
whose span took no longer than this many milliseconds and has no children
are not sent: a list rendering a partial per row would make a span per row
that tells nothing. Templates that failed are always sent. Default 1; 0
sends them all. The client reports count the spans left out as
`ignored`, as those of ["ignore\_spans"](#ignore_spans).

### before\_breadcrumb

    Sentry::SDK->init({
      before_breadcrumb => sub ($breadcrumb, $hint) {
        return undef if ($breadcrumb->{category} // '') eq 'query';
        return $breadcrumb;
      },
    });

Called for every breadcrumb before it is added to the scope, with the hint
given to ["add\_breadcrumb"](#add_breadcrumb). Return the (modified) breadcrumb, or `undef`
to drop it.

### max\_breadcrumbs

The number of breadcrumbs kept per scope and attached to an event (the
newest of all scopes in effect), default 100 or the value of the
`SENTRY_MAX_BREADCRUMBS` environment variable. Breadcrumbs are attached to
errors and messages, not to spans.

### max\_value\_length

Strings of the data in events are cut after this many characters, default
8192: breadcrumbs (e.g. SQL statements), request data (e.g. header
values), contexts, extra data, the user and the parameters of messages.
0 disables the limit. Attributes of spans, logs and metrics are cut after
100,000 characters instead (see ["TRACING"](#tracing)). Messages and exception
values are sent whole: Sentry limits them, and
[the spec](https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/)
asks SDKs not to; only exception values beyond 65,536 characters are cut.
Tag values, also those of spans, are always sent as strings of at most
200 characters.

Text in events, logs and metrics may be Perl characters or bytes. Byte
strings (without Perl's UTF-8 flag, e.g. CGI parameters, values from DBI
or messages of `die` in code without `use utf8`) that are valid UTF-8 are
sent as UTF-8 text, others as Latin-1, hash keys included; limits count
characters. Rarely, Latin-1 text happens to be valid UTF-8 as well (e.g.
`Ã©`) and is then shown decoded; decode such text in the application.

### normalize\_depth and normalize\_max\_breadth

Limits for the data of contexts, extra, user, request and breadcrumbs:
structures deeper than `normalize_depth` levels (default 10) are replaced by
`[Object]` or `[Array]`, only the first `normalize_max_breadth` (default
1000) keys or items are kept. Reference cycles are broken, objects are sent
as the result of their `TO_JSON` method or as string. At most 100,000
values of this data are sent per event: references to the same data are
copied each time, which within these limits could still amount to
billions of values. Beyond that, structures are replaced as well.

### attach\_stacktrace

Messages (["capture\_message"](#capture_message), and events with a message but no stack
trace) get the stack trace of the place they were captured at, as
[synthetic exception](https://develop.sentry.dev/sdk/telemetry/errors/#capturemessage):
Sentry groups them by its frames and titles them by the function of the
top frame of the application. The message stays the event's message; the
synthetic exception is no error of the session, nor does
["ignore\_errors"](#ignore_errors) apply to it. Disabled by default: Sentry groups messages
by their text then.

### enable\_logs

    Sentry::SDK->init({ enable_logs => ['Log4perl'] });

The logging integrations whose messages are sent as Sentry logs as well
(see ["LOGS"](#logs)), by their name in `Sentry::Integration::`: `Log4perl`
([Log::Log4perl](https://metacpan.org/pod/Log%3A%3ALog4perl)) and `MojoLog` ([Mojo::Log](https://metacpan.org/pod/Mojo%3A%3ALog)). Each sends from the
`logs_level` of the integration on (default `info`, see
["logs\_level" in Sentry::Integration::Logging](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALogging#logs_level)). None by default: logs count
against a quota of their own, and an application may log a lot. As the
[spec](https://develop.sentry.dev/sdk/telemetry/logs/#spec-auto-emitted-logs)
asks, each integration is turned on by name, so that a logging
integration added in a later version sends nothing until it is named.
An application's own logging integration, built on
[Sentry::Integration::Logging](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALogging) and configured in ["integrations"](#integrations), is
named by its class (`enable_logs => ['My::App::Logging']`). `init`
dies on a true value instead of a list, and on names of no such
integration, naming the valid ones; a false value is the same as `[]`. Logs sent with ["logger"](#logger) do not need
it.

Defaults to the `SENTRY_ENABLE_LOGS` environment variable, the names
separated by commas (`SENTRY_ENABLE_LOGS=Log4perl,MojoLog`). So a
deployment can turn logs on per host or environment without changing the
application's code; the option given to `init` takes precedence.

### context\_tags

    Sentry::SDK->init({ context_tags => ['request_id', 'tenant'] });

    Log::Log4perl::MDC->put(tenant => 'acme');

Keys of the logging context whose values become tags of errors and
messages (see
[log context](https://develop.sentry.dev/sdk/foundations/client/configuration/#log-context)):
those of the [Log::Log4perl::MDC](https://metacpan.org/pod/Log%3A%3ALog4perl%3A%3AMDC), over tags of the same name of the
scopes, also on events not logged through Log4perl. Values that are not
plain strings or numbers are left out. [Mojo::Log](https://metacpan.org/pod/Mojo%3A%3ALog) has no context of
named values (its `context` is a list of strings), so it has none to
take.

### batch\_flush\_interval

    Sentry::SDK->init({ batch_flush_interval => 1 });

The seconds after which a batch of logs or metrics is due (see ["LOGS"](#logs)),
and the spans waiting for the end of their root span (see ["TRACING"](#tracing)),
default 5 as the
[spec](https://develop.sentry.dev/sdk/foundations/processing/batch-processor/)
suggests: shorter gets them to Sentry sooner, longer sends fewer envelopes.
A number of seconds above 0, at most 30: longer would trouble Sentry in
grouping the spans of a trace
([spec](https://develop.sentry.dev/sdk/foundations/processing/batch-processor/)).
A due batch is sent with the next log or metric value, by the sender
process, at the end of a request where nothing else would send it, or
when an integration checks while the loop waits (see
[Sentry::Integration::AnyEvent](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AAnyEvent), [Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK)); a
script that idles sends it at exit.

### max\_attachment\_size

Attachments ([Sentry::Attachment](https://metacpan.org/pod/Sentry%3A%3AAttachment)) larger than this many bytes are not
sent, default 20 MiB.

### capture\_failed\_requests

    Sentry::SDK->init({ capture_failed_requests => 0 });

Capture responses of outgoing HTTP requests with a status of
["failed\_request\_status\_codes"](#failed_request_status_codes) to a URL of ["failed\_request\_targets"](#failed_request_targets) as
errors, as
[HTTP client errors](https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors):
with the exception `HTTPClientError` (`HTTP Client Error with status
code: 503 from https://api.example.com`, with the stack of the call; of a
non-blocking request, whose response arrives in the event loop, the stack
where it was sent), the request (method, URL as spans record it, query) and the `response`
context (status code, body size).

Server errors and throttling (5xx, 429), the backend's, group by server
(scheme, host in lower case, port unless the scheme's) and status code:
one issue per backend and status, rather than one per place calling it,
per retry or per path (names in paths, e.g. `/articles/news/`, would
make one per name). A 500 stays apart from the 502 of a deploy; the
events have the URLs. Other statuses (e.g. a 404 in
["failed\_request\_status\_codes"](#failed_request_status_codes)), mostly the caller's mistake with an
endpoint, group by method and path with ids as `*`, too. The spec's
message gets what the issue groups, so that issues of different backends
do not look the same: `... 502 from https://api.example.com`, `... 404
for GET https://api.example.com/items/*`. The spec leaves grouping open;
a fingerprint set in ["before\_send"](#before_send) wins.

A unit of work captures each such failure once, by the fingerprint the
SDK gives it (not one ["before\_send"](#before_send) sets): retries and further calls
to the failing backend make no more events. They are breadcrumbs of its
later events, and count as `event_processor` in the client reports.
Units of work are each request a web integration serves (CGI too) and
the blocks of ["with\_isolation\_scope"](#with_isolation_scope), ["continue\_trace"](#continue_trace) and
["new\_trace"](#new_trace); threads of [Coro](https://metacpan.org/pod/Coro) belong to the one they were created
in, so do timers and watchers set up in a request (e.g. a recurring one
of a long poll), for as long as they run. A block of
["with\_isolation\_scope"](#with_isolation_scope) in a request is a unit of work of its own.
["before\_send"](#before_send) and ["sample\_rate"](#sample_rate) decide on the first alone: dropped,
the unit of work reports none of that failure, for a server error none
of that server and status. A unit of work that lasts (e.g.
["with\_isolation\_scope"](#with_isolation_scope) around the loop of a daemon) captures a failure
once for as long. Outside of units of work (a script, a daemon, a thread
of Coro created outside of them), every failure is captured.

Only responses of a server count: a request that got none (connection,
TLS, timeout) is a span with status `error`, not an event, even if its
client makes up a status for it (LWP::UserAgent's 500 with
`Client-Warning: Internal response`, HTTP::Tiny's 599, AnyEvent::HTTP's
59x).

Enabled by default, unlike the spec, which keeps it off for privacy
reasons until a major version: without ["send\_default\_pii"](#send_default_pii), the event
carries no headers of request and response (so no cookies) and no values
of the query, only its names (`token=[Filtered]&page=[Filtered]`); tokens
in the path are `*`, as in spans. With ["send\_default\_pii"](#send_default_pii), it has the
headers (without the trace headers; `Authorization`, cookies and other
sensitive ones filtered) and the query (sensitive parameters filtered).
Bodies are never sent. Requests to relative URLs, the application's own
(e.g. those of [Test::Mojo](https://metacpan.org/pod/Test%3A%3AMojo)), are not captured: their errors are the
application's own events.

["before\_send"](#before_send) gets the client's request and response in the hint, as
`request` and `response`: [HTTP::Request](https://metacpan.org/pod/HTTP%3A%3ARequest) and [HTTP::Response](https://metacpan.org/pod/HTTP%3A%3AResponse) of
[LWP::UserAgent](https://metacpan.org/pod/LWP%3A%3AUserAgent), [Mojo::Message::Request](https://metacpan.org/pod/Mojo%3A%3AMessage%3A%3ARequest) and
[Mojo::Message::Response](https://metacpan.org/pod/Mojo%3A%3AMessage%3A%3AResponse) of [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent); for [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny) and
[AnyEvent::HTTP](https://metacpan.org/pod/AnyEvent%3A%3AHTTP), which have no request objects, a hash of `method`,
`url` and `headers`, and their response (HTTP::Tiny's hash, AnyEvent's
`[$body, \%headers]`). A GraphQL request whose response has errors is
captured whatever its status (see [Sentry::Integration::GraphQLClient](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AGraphQLClient)).

### failed\_request\_status\_codes

    Sentry::SDK->init({ failed_request_status_codes => [[500, 599], 429] });

The statuses of responses ["capture\_failed\_requests"](#capture_failed_requests) captures: codes and
`[min, max]` ranges of them. Default: `[[500, 599]]`.

### failed\_request\_targets

    Sentry::SDK->init({
      failed_request_targets => ['api.example.com', qr{^https://internal\.}],
    });

The URLs whose failed requests ["capture\_failed\_requests"](#capture_failed_requests) captures,
matched like ["trace\_propagation\_targets"](#trace_propagation_targets): a string matches URLs
containing it, a regex those it matches. The URL is matched as the
application requested it, before scrubbing. Default: all.

### include\_source\_context

Stack trace frames carry the surrounding lines of source code. Enabled by
default. Only Perl files (`.pm`, `.pl`, `.t`, `.cgi`, `.fcgi`,
`.psgi`, `.plx`, and files without extension starting with a `perl`
shebang line) and templates (`.ep`, `.mt`, `.tt`, `.tt2`, `.tmpl`,
`.tx`) of up to 1 MB are read; file names in stack traces can be set by
code (`#line`) and must not make the SDK send arbitrary files. Frames of
templates (see [Sentry::Integration::TemplateToolkit](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ATemplateToolkit),
[Sentry::Integration::HTMLTemplate](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AHTMLTemplate), [Sentry::Integration::MojoTemplate](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoTemplate))
carry the lines of the file the template engine read, whatever its
extension, none for templates
without a file (text, a `DATA` section) or a known line.
Hard-coded credentials are masked: string literals assigned to sensitive
names (`password => 'S3cret'` becomes `password => '[Filtered]'`,
also with `=` and `:` and in `q()` and double quotes) and what
["text" in Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber#text) finds (URLs with user info, bearer tokens,
private keys); see ["source\_code" in Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber#source_code) for what it
misses. The masking takes the built-in names and ["denylist"](#denylist), not
["event\_scrubber"](#event_scrubber). Set to 0 to send no source code to Sentry.

### source\_context\_exclude

    Sentry::SDK->init({ source_context_exclude => ['conf', qr/Secrets/] });

Files whose source lines are never sent (nor taken into the fingerprint
of ["group\_by\_context\_line"](#group_by_context_line)), e.g. configuration modules holding
credentials. A string is a path, relative ones relative to
["project\_root"](#project_root): the file itself and every file below it as a directory
(`conf` matches `conf/Db.pm`, not `conference.pm`). A regex is matched
against the absolute path of the file. Paths are compared as given,
else by their real paths, as files to ["project\_root"](#project_root). A single string or regex may be given for a
list of one. Their frames are sent without source lines, as
with ["include\_source\_context"](#include_source_context) off.

### group\_by\_context\_line

Sentry groups the stack traces of Perl by module (or file name) and
function of their frames, not by line or code: errors at different places
of one subroutine, or in different anonymous subroutines of a package
(route callbacks, [Try::Tiny](https://metacpan.org/pod/Try%3A%3ATiny) blocks, promise and event loop callbacks),
end up in one issue. For Python, JavaScript (browser and Node), PHP and Ruby
it also takes the line of code of each frame. Enabled by default, the SDK
does the same for Perl: errors and messages with a stack trace get the
fingerprint `['{{ default }}', ...]` with the source line of each frame
Sentry groups by (those of the application, if any), whitespace collapsed:
lines longer than 120 characters are left out, as are frames repeating the
one before. Stack trace rules of the Sentry project (`-group`, `+app`)
apply to the default grouping only, not to these lines. Without source lines
(["include\_source\_context"](#include_source_context) off, files not readable) the event is left to
Sentry's grouping.

It is set after ["before\_send"](#before_send), from the frames it leaves: a fingerprint
of the application (set on the scope, the event or by `before_send`) is
kept as it is, source lines `before_send` removes stay out. Data scrubbing
rules of the Sentry server for source code don't reach the fingerprint; the
lines are those sent, hard-coded credentials masked (see
["include\_source\_context"](#include_source_context)). Turn this off if the source code must not be
sent at all. Editing a line of a frame starts a new issue for its errors,
as Sentry's grouping by code does for Python, JavaScript, PHP and Ruby.

Set to 0 to leave grouping to Sentry, e.g. once your Sentry groups Perl by
line of code itself.

### include\_local\_variables

Stack trace frames of exceptions carry the values of the lexical (`my`)
variables in scope where the exception was thrown; in a named subroutine,
the lexicals of the file only if it uses them.
Enabled by default (with [PadWalker](https://metacpan.org/pod/PadWalker), a dependency of
the SDK). Set to 0 to send none.

Frames taken where an event is captured carry them as well: those of
messages with ["attach\_stacktrace"](#attach_stacktrace), and those of an exception that was
never thrown where the die handler saw it (["capture\_exception"](#capture_exception) takes the
stack of its caller then). These frames are still live,
their values are taken right then, within the same limits.

Perl unwinds the frames before an exception can be captured, so the
values are taken when it is thrown, by the die handler (see
[Sentry::Integration::DieHandler](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADieHandler)), and copied right away, so that no
object lives longer because of it. That happens at every `die`, also of
exceptions caught right away, which must be cheap:

- Every frame of application code (see
["in\_app\_include, in\_app\_exclude"](#in_app_include-in_app_exclude)), up to the innermost 50 of a deep
recursion; never those of libraries or the SDK.
- Up to 10 variables per frame. Arrays and hashes are sent with their first
10 items or keys, and so are the structures in them, up to 3 levels deep,
while about 50 such nested values per frame last, shared among the
variables; further ones are sent as `[Array]` or `[Object]`. Strings and
keys are cut after 1024 characters. Objects are sent as their string, without
calling `TO_JSON`: an object overloading `""` as that string, others as
`Class=HASH(0x...)`. No other overload is called (through `fallback`,
stringifying a [DBIx::Class::ResultSet](https://metacpan.org/pod/DBIx%3A%3AClass%3A%3AResultSet) would count its rows in the
database). Tied variables and hashes a loop iterates over with `each` are
not looked into.
- About 100,000 characters of strings and keys per stack trace, so that
events stay small: further values are left out like those beyond the
first 10, and the frames further out carry none.
- Variables are taken for up to 200 exceptions thrown per second and
process, also those caught right away; the frames of further exceptions
carry none, so that code throwing and catching in a loop stays cheap.
Events send variables of up to 50 stacks (exceptions or captured events)
per second and process; the frames of further ones carry none. Exceptions
the application catches do not count here. A rethrown exception keeps the
variables of its first throw.

The values are scrubbed like the other data of the event (see
["denylist"](#denylist)): `$password` or the `Authorization` key of `%headers` are
sent as `[Filtered]`.

### integrations

    Sentry::SDK->init({
      integrations => [My::Integration->new],
    });

Adds custom integrations and configures the default ones: an instance of a
default integration class replaces the default instance. Load the class
first: the SDK loads the code of a default integration only once the
application loads a module it instruments.

    use Sentry::Integration::DBI;

    Sentry::SDK->init({
      integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
    });

Integrations instrument a module once it is loaded, regardless of whether it
is loaded before or after `init`. They never load modules themselves. Their
constructors die on unknown arguments, so a misspelt one is noticed.

### default\_integrations

    Sentry::SDK->init({ default_integrations => 0 });

Set to a false value to skip the integrations that are enabled by default
(see ["INTEGRATIONS"](#integrations)), including the die handler that reports uncaught
exceptions. Custom ["integrations"](#integrations) are enabled nevertheless.

Integrations patch code process-wide and only once, but a patched call is
only recorded while the current client has the integration enabled. An
`init` with other integration options therefore takes effect.

### disabled\_integrations

    Sentry::SDK->init({
      disabled_integrations => ['Sentry::Integration::Redis'],
    });

Integrations not to use, as class names or instances: e.g. one default
integration, keeping the others.
A class that is neither an integration of the SDK nor one of
["integrations"](#integrations) (e.g. misspelt) is ignored with a warning.

### transport

    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });

The [Sentry::Transport](https://metacpan.org/pod/Sentry%3A%3ATransport) that delivers the envelopes: an instance, or the
name of a class, which is loaded and created with `from_options` by
`init` (if that dies, `init` warns and the SDK stays off). Defaults
to [Sentry::Transport::Http](https://metacpan.org/pod/Sentry%3A%3ATransport%3A%3AHttp). With a transport given, the SDK captures
events also without ["dsn"](#dsn), e.g. into [Sentry::Transport::Memory](https://metacpan.org/pod/Sentry%3A%3ATransport%3A%3AMemory); tests of
an application use [Sentry::Test](https://metacpan.org/pod/Sentry%3A%3ATest), which does that for every `init`.

### debug

Enables debug printing of all contexts to STDERR.

Debug printing can also be enabled with the `SENTRY_DEBUG` environment
variable: `SENTRY_DEBUG=1` (or another of the words of
["send\_default\_pii"](#send_default_pii)) enables all contexts, a comma separated list of
context names only the matching ones, `*` works as wildcard
(e.g. `SENTRY_DEBUG=Tracing,Sentry::Transport::*`). The `debug` option
takes precedence: true enables all contexts, false none. Each `init` sets
debug printing anew, a later one without the option back to
`SENTRY_DEBUG`. Only the option makes `init` die on unknown options.

## add\_breadcrumb

    Sentry::SDK->add_breadcrumb({
      category => 'auth',
      message => 'Authenticated user ' . user->{email},
      level => Sentry::Severity::INFO,
    });

    Sentry::SDK->add_breadcrumb(\%breadcrumb, \%hint);

Adds the breadcrumb to the isolation scope. The optional hint is passed to
["before\_breadcrumb"](#before_breadcrumb).

You can manually add breadcrumbs whenever something interesting happens. For example, you might manually record a breadcrumb if the user authenticates or another state change happens.

## add\_feature\_flag

    my $enabled = $flags->is_enabled('new-checkout');
    Sentry::SDK->add_feature_flag('new-checkout' => $enabled);

Records the result of a feature flag evaluation: call it wherever the
application evaluates a flag. Sentry shows the flags of an error in its
Feature Flags section and can tell which flags errors come with.

The result is recorded in the isolation scope, which keeps the 100 flags
evaluated last (see [Sentry::FeatureFlags](https://metacpan.org/pod/Sentry%3A%3AFeatureFlags)); the errors and messages
captured in the request or job carry them as `flags` context. The active
span, if any, gets the attribute `flag.evaluation.new-checkout`, for the first 10 flags evaluated
in it (see ["set\_flag" in Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan#set_flag)).

The result must be a boolean, as the
[spec](https://develop.sentry.dev/sdk/foundations/client/integrations/feature-flags/#the-add_feature_flag-api)
demands: the result of a comparison (`!!1`, `$variant eq 'b'`), a
JSON boolean, `\1` or `\0`, or `1` or `0`. Other values, e.g.
`'off'`, `''` or `undef`, are ignored with a warning, as Perl's truth
would make most of them true. Record flags of other types (variants,
numbers) as tags (["set\_tag, set\_tags"](#set_tag-set_tags)).

To forget the flags evaluated so far, e.g. of a job reusing its scope,
see ["clear\_feature\_flags" in Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope#clear_feature_flags).

## capture\_exception

    eval { $app->run() };
    if ($@) {
      Sentry::SDK->capture_exception($@);
    }

You can pass an error object to capture\_exception() to get it captured as event. It's possible to throw strings as errors.

Stack traces are taken from the exception if it carries one: Mojo::Exception,
Exception::Class, Throwable with StackTrace::Auto and others providing a
[Devel::StackTrace](https://metacpan.org/pod/Devel%3A%3AStackTrace) via `trace` or `stack_trace`. String exceptions get the
stack trace recorded by the die handler integration, others the one of the
`capture_exception` call. Exceptions found via
`cause`, `previous` or `previous_exception` are reported as chained
exceptions.

Sentry groups an exception by its type and stack frames, and titles the
issue with its type and value. The type is the class of an object (with
the type of a [Template::Exception](https://metacpan.org/pod/Template%3A%3AException), e.g. `Template::Exception[file]`),
`Error` for a string and the reference type (e.g. `HASH`) for an
unblessed reference. The value is the message (of objects: their
`message` method, else `get_message`, else their stringification)
without what the frames
show and what differs per call: the place perl appends (` at FILE line
N.`, also with `, <FH> line N`, and without the dot as [autodie](https://metacpan.org/pod/autodie)
appends it), on the last line only, `...propagated`
lines and appended stack traces ([Carp](https://metacpan.org/pod/Carp)'s `confess`, [Devel::StackTrace](https://metacpan.org/pod/Devel%3A%3AStackTrace)).
An unblessed reference is dumped. A string exception a die handler
wrapped in an object (Mojolicious, in a [Mojo::Exception](https://metacpan.org/pod/Mojo%3A%3AException)) is reported as
the string, and an exception a framework caught and died with in a message
of its own (CGI::Application's callbacks) as that exception. Errors DBI
raises get a type naming the SQLSTATE or the driver's error code (see
["Error types" in Sentry::Integration::DBI](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADBI#Error-types)).

Exceptions nobody catches, which end the program, are captured
automatically (see [Sentry::Integration::DieHandler](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ADieHandler)).

All `capture_*` functions return the id of the event, or `undef` if it
was not sent (no DSN, dropped by sampling, ["ignore\_errors"](#ignore_errors),
["before\_send"](#before_send) or an event processor, or an error inside the SDK).

## last\_event\_id

    my $event_id = Sentry::SDK->last_event_id;

The id of the last error or message event sent in the current isolation
scope (i.e. by this request; spans don't count), e.g. to show it to
the user. `undef` if none was sent.

## capture\_message

    Sentry::SDK->capture_message('Payment provider slow');
    Sentry::SDK->capture_message('Payment provider slow', 'warning');
    Sentry::SDK->capture_message('Payment provider slow', \%capture_context);
    Sentry::SDK->capture_message(
      'Payment provider slow',
      'warning',
      \%capture_context,
    );

    Sentry::SDK->capture_message('Cart %s has %d items', [$cart_id, $count]);
    Sentry::SDK->capture_message(
      'Cart %s has %d items',
      [$cart_id, $count],
      'warning',
    );
    Sentry::SDK->capture_message(
      'Cart %s has %d items',
      [$cart_id, $count],
      \%capture_context,
    );
    Sentry::SDK->capture_message(
      'Cart %s has %d items',
      [$cart_id, $count],
      'warning',
      \%capture_context,
    );

Captures a message (level `info` unless given) and returns the event id,
`undef` if nothing was sent. The capture context is the data of this event
only, as for ["capture\_exception"](#capture_exception) (`level`, `tags`, `extra`,
`contexts`, `user`, `fingerprint`). Each argument after the message is
optional and told by its type, in this order: the parameters (a list), the
level (text), the capture context (a hash); a `level` in the capture
context takes precedence over the level argument.

Sentry groups messages by their text, of which it ignores only numbers,
UUIDs and the like, not names, product codes or paths:
`"Cart $cart_id is empty"` would open an issue for each cart id that is
not a number. Pass the variable parts as a list after a template with
`sprintf` placeholders instead, the same way as for ["logger"](#logger): Sentry
then groups by the template, and the event shows the formatted text. The
event gets a
[logentry](https://develop.sentry.dev/sdk/foundations/envelopes/event-payloads/message/)
with the template as `message`, the parameters as `params` and the text
as `formatted`, which ["before\_send"](#before_send) can change, e.g. to remove a
parameter; such an event has no `message`. The parameters are data of
the event like `extra`, limited by ["max\_value\_length"](#max_value_length) and the other
limits. Like the text of the message, they are sent as given, as the
spec demands for what the application sets
([user-set data](https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing)).

A list is always the parameters, the capture context is never one. A
template that does not match its parameters is sent formatted as well as
`sprintf` can, without a warning; an empty list sends the template as
message without formatting it, so that `%` needs no escaping there. The
template is code: put input of users into the parameters, never into the
template.

## capture\_event

    Sentry::SDK->capture_event(\%data);

Captures a manually created event and sends it to Sentry.

## capture\_feedback

    my $event_id = Sentry::SDK->capture_feedback({
      message => 'The checkout button does nothing',
      name => 'Jane Doe',
      contact_email => 'jane@example.com',
      url => 'https://example.com/checkout',
      associated_event_id => Sentry::SDK->last_event_id,
    });

Sends [feedback](https://develop.sentry.dev/sdk/telemetry/feedbacks/) of a
user, e.g. from a feedback form, which Sentry shows under User Feedback and
with the event of `associated_event_id`. The fields are those of
[the spec](https://develop.sentry.dev/sdk/telemetry/feedbacks/#capture-feedback):
`message` (required), `contact_email`, `name`, `url`,
`associated_event_id` and `replay_id`; others are left out with a
warning.
Feedback gets the data of the scopes, their attachments, and those of the
optional hint:

    Sentry::SDK->capture_feedback(
      { message => $text },
      { attachments => [{ bytes => $screenshot, filename => 'screen.png' }] },
    );

It is neither sampled nor passed to ["before\_send"](#before_send), but to
["before\_send\_feedback"](#before_send_feedback). Then it is validated as it would be sent, as
[the spec](https://develop.sentry.dev/sdk/telemetry/feedbacks/#client-side-input-validation)
says: feedback without message, with a message of more than 4096
characters (which Sentry rejects) or with an `associated_event_id` that
is no event id is dropped with a warning (client report reason
`invalid`). Returns the event id, `undef` if nothing was sent;
["last\_event\_id"](#last_event_id) stays as it is.

## logger

    Sentry::SDK->logger->info('Order %s placed', [$order_id], {
      'order.items' => 3,
    });

The logger sending structured logs to Sentry, see [Sentry::Logs](https://metacpan.org/pod/Sentry%3A%3ALogs) and
["LOGS"](#logs).

## metrics

    Sentry::SDK->metrics->count('order.placed');
    Sentry::SDK->metrics->distribution('order.value', $total, { unit => 'euro' });

Sends metrics to Sentry, see [Sentry::Metrics](https://metacpan.org/pod/Sentry%3A%3AMetrics) and ["METRICS"](#metrics).

## configure\_scope

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tag(foo => 'bar');
      $scope->set_user({ id => 1, email => "john.doe@example.com" });
    });

Passes the isolation scope to the callback, i.e. the data applies to
the whole request or job, not only to the innermost ["with\_scope"](#with_scope) block.
See ["SCOPES"](#scopes) and [Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope).

## set\_tag, set\_tags

    Sentry::SDK->set_tag(page_locale => 'de-at');
    Sentry::SDK->set_tags({ page_locale => 'de-at', tenant => 'acme' });

Sets tags on the isolation scope. Tags are indexed by Sentry and can be
searched and filtered by. They go with events only; spans, logs and
metrics get the scope's attributes instead (["set\_attributes"](#set_attributes)).

## set\_extra, set\_extras

    Sentry::SDK->set_extra(order => { id => 42, items => 3 });
    Sentry::SDK->set_extras({ order => { id => 42 }, cart => [...] });

Sets additional data on the isolation scope. It is not indexed.

## set\_attributes

    Sentry::SDK->set_attributes({
      'app.tenant' => 'acme',
      'app.cache.size' => { value => 512, unit => Sentry::Unit::KIBIBYTE },
    });

Sets attributes on the isolation scope, which the logs, metrics and spans
of the request or job get: see ["set\_attribute, set\_attributes, remove\_attribute" in Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope#set_attribute-set_attributes-remove_attribute)
for values, removal and precedence. Events do not get them.

## set\_context

    Sentry::SDK->set_context(character => {
      name => 'Mighty Fighter',
      level => 19,
    });
    Sentry::SDK->set_context(character => undef); # removes it

Sets (or, with `undef`, removes) a named context on the isolation scope.

## set\_user

    Sentry::SDK->set_user({ id => 42, username => 'jane' });

Sets the user on the isolation scope. Mind your privacy obligations.

## set\_level

    Sentry::SDK->set_level(Sentry::Severity::WARNING);

Sets the level of all events captured in the isolation scope.

## set\_transaction\_name

    Sentry::SDK->set_transaction_name('GET ' . ref $page);
    Sentry::SDK->set_transaction_name('checkout', 'view');

Renames the root span of the request (or job), with the source `custom`
unless given (`custom`, `route`, `url`, `component`; see
["name\_source" in Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan#name_source)), and gives errors captured in the
isolation scope the same name (their `transaction`). The
framework integrations keep a `custom` name, and a `route` name over
their names after components (e.g. run modes) or URLs. Same as
`Sentry::SDK->get_isolation_scope->set_transaction_name`, see
["set\_transaction\_name" in Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope#set_transaction_name).

## http\_transaction\_name

    Sentry::SDK->set_transaction_name(
      Sentry::SDK->http_transaction_name($query->request_method, '/articles/:id'),
      'route',
    );

The name of an HTTP request as the web integrations make it:
the method, then the route, run mode or path given. Methods of RFC 9110
and `PATCH` are named in upper case, others `_OTHER` (so that clients
can't invent names), none `GET`. For applications that route requests
themselves (see ["Routes" in CGI::Application::Plugin::Sentry](https://metacpan.org/pod/CGI%3A%3AApplication%3A%3APlugin%3A%3ASentry#Routes)).

## with\_scope

    Sentry::SDK->with_scope(sub ($scope) {
      $scope->set_tag(batch => $batch_id);
      Sentry::SDK->capture_message('batch failed');
    });

Runs the callback with a clone of the current scope as current
scope, so that changes don't outlive the callback. Returns the callback's
result and rethrows its exceptions.

Top-level functions such as ["set\_tag, set\_tags"](#set_tag-set_tags) write to the isolation scope, so
their data outlives the block; change the scope given to the callback
instead.

An active span started in the block forks the current scope (see
["start\_span"](#start_span)): until it ends, `$scope` is no longer the current scope,
and data set on `$scope` meanwhile does not reach the span's events. Set
it before starting the span, or on `Sentry::SDK->get_current_scope`.

`$scope->clear_breadcrumbs` on the given scope also hides the
breadcrumbs the global and isolation scope hold at that moment from events
captured in the block: the event gets no breadcrumb added before, but
those added afterwards to any scope.

## with\_isolation\_scope

    Sentry::SDK->with_isolation_scope(sub ($scope) {
      Sentry::SDK->set_user({ id => $job->user_id });
      $job->run;
    });

Runs the callback with clones of the isolation and the current scope, e.g.
for a job of a worker process. The callback gets the isolation scope.
Returns the callback's result and rethrows its exceptions.

## get\_global\_scope, get\_isolation\_scope, get\_current\_scope

    Sentry::SDK->get_isolation_scope->set_tag(tenant => 'acme');

The scopes in effect, see ["SCOPES"](#scopes) and [Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope).

## get\_client

    my $client = Sentry::SDK->get_client;

The client of the current scope, else of the isolation scope, else of the
global scope, where ["init"](#init) puts it. Never `undef`: before ["init"](#init) and
without DSN it is a [Sentry::Client::NoOp](https://metacpan.org/pod/Sentry%3A%3AClient%3A%3ANoOp), which sends nothing. Its
options are readable with `Sentry::SDK->get_client->get_options` (see
[Sentry::Options](https://metacpan.org/pod/Sentry%3A%3AOptions)).

    return if !Sentry::SDK->get_client->is_active;

Whether the SDK is initialized and sends: the client is
[active](https://develop.sentry.dev/sdk/foundations/client/#active-state)
from ["init"](#init) with a DSN or transport until it is closed.

## get\_current\_span

    my $span = Sentry::SDK->get_current_span;
    $span->set_attribute('cache.hit' => !!1) if $span;

The active span of the current scope, else of the isolation or global
scope, if any: a [Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan), or a
[Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan) while the trace is not sampled.

## ignore\_current\_request

    sub cgiapp_prerun($self, $run_mode) {
      Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
    }

Ignores the spans of the unit of work running now: of the request being
served, or in a script or job of the current run, i.e. the span started
without parent (see ["start\_span"](#start_span)) with all its children. For decisions
taken after it started, which ["traces\_sampler"](#traces_sampler) and ["ignore\_spans"](#ignore_spans)
cannot know. Its spans wait in a buffer until it ends (see ["TRACING"](#tracing)):
those not sent yet are dropped, and so are the spans ending later;
children started later are not recorded. Each is counted as `ignored` in
the client reports. Children sent already, after
["batch\_flush\_interval"](#batch_flush_interval) (5 seconds) or with 1000 spans or 1 MB waiting,
cannot be recalled: Sentry shows them without the span of the unit of
work. Until it ends, outgoing requests pass on a negative sampling
decision (`sentry-trace` ending in `-0`, baggage with
`sentry-sampled=false`), also those of spans started before: the
services called do not record spans whose parent never arrives. Requests
made before have passed on the positive one, and those services' spans
show without their parent. Errors are still captured, with that negative
decision in their dynamic sampling context while the span runs. In a
forked child, only the child's spans are dropped
(see ["TRACING"](#tracing)). Does nothing while no span is recorded, or once the
span of the unit of work has ended.
See also ["ignore" in Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan#ignore).

## start\_span

    my $span = Sentry::SDK->start_span({
      name => 'resize images',
      attributes => { 'sentry.op' => 'task', 'image.count' => scalar @images },
    });
    ...;
    $span->end;

    my $pdf = Sentry::SDK->start_span(
      { name => 'render invoice PDF' },
      sub ($span) { render_pdf($invoice) },
    );

Starts a span, see
[starting spans](https://develop.sentry.dev/sdk/telemetry/spans/#starting-spans).
Takes a hash reference of options and, optionally, a block (see
["With a block"](#with-a-block)):

- name

    The name of the span.

- attributes

    A hash of attributes: strings, numbers, booleans or lists of them (see
    ["set\_attribute" in Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan#set_attribute)). `sentry.op` is the operation,
    `sentry.segment.name.source` the source of a root span's name (default
    `custom`).

- parent\_span

    The parent span. Default: the active span (see ["get\_current\_span"](#get_current_span));
    without one, the span is a root span. `undef` starts a root span even
    while a span is active.

- active

    Whether the span becomes the active span until it ends, so that spans
    started meanwhile are its children. Default true. An active span forks
    the current scope: the fork holds the span and is in effect in its place
    until the span ends, so that data set on the current scope meanwhile
    belongs to the span (see ["SCOPES"](#scopes)). Ending it puts the scope before in
    effect again, with the span that was active before, unless another span
    or a block (e.g. of ["with\_scope"](#with_scope)) is in effect by then; callbacks bound
    meanwhile (see ["bind\_scopes" in Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope#bind_scopes)) keep the fork and get the
    span active before it. A span ending inside a block (e.g. of
    ["with\_scope"](#with_scope)) cannot put the scope before back: when the block ends, the
    fork is in effect again, without span, until the block around it ends.

- links

    Links to spans of other traces, see ["add\_link" in Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan#add_link).

A root span joins the trace the isolation scope continues (see
["continue\_trace"](#continue_trace)), else it starts a trace; it is sampled then (see
["traces\_sample\_rate"](#traces_sample_rate)). Returns a [Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan), or a
[Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan) if it is not sampled, ignored (see
["ignore\_spans"](#ignore_spans)) or tracing is disabled. End it with
`$span->end`; it is sent then (see ["TRACING"](#tracing)). A span that is never
ended is not sent.

Always end a root span you start, also when the code dies (e.g. in a
guard or `finally`, or with a block): an active root span and the scopes
it started in hold each other, so one never ended stays in memory with its
scopes. Child spans hold their scope weakly; the root spans of requests are
ended by the framework integrations.

### With a block

Given a block, `start_span` calls `$code->($span)` with the new span,
the active span while it runs (unless `active => 0`), and ends the span
when the block is left: when it returns, dies, or loop control or `exit`
leaves it. It returns what the block returns, in the context
`start_span` is called in. If the block dies, the span gets status
`error` unless the block set one, and the exception passes unchanged: it is
not caught and rethrown, so `$SIG{__DIE__}` runs once per `die`, and `$@`
is what it would be without the span. `$!` and `$?` are what the block
left. Afterwards the span active before is active again (see
[setting spans on scope](https://develop.sentry.dev/sdk/telemetry/spans/#spec-span-on-scope)).
The block runs also if the span is not recorded (it gets a
[Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan)), and while the SDK is not initialized.

## new\_trace

    Sentry::SDK->new_trace(sub ($scope) {
      Sentry::SDK->start_span({ name => 'nightly cleanup' }, sub ($span) { ... });
    });

Runs the callback in a new isolation scope (see ["with\_isolation\_scope"](#with_isolation_scope))
with a trace of its own and no active span, e.g. for each job of a worker
that should not belong to the trace of the code around it. Returns the
callback's result and rethrows its exceptions.

## continue\_trace

    my $result = Sentry::SDK->continue_trace(
      {
        'sentry-trace' => $message->{sentry_trace},
        baggage => $message->{baggage},
      },
      sub ($scope) {
        Sentry::SDK->start_span(
          {
            name => 'process message',
            attributes => { 'sentry.op' => 'queue.process' },
          },
          sub ($span) { ... },
        );
      },
    );

Runs the callback in a new isolation scope (see ["with\_isolation\_scope"](#with_isolation_scope))
that continues the trace of the given `sentry-trace` and `baggage`
header values. Header names are case-insensitive; CGI variable names
(`HTTP_SENTRY_TRACE`) work as well, so `\%ENV` of a CGI request will do.
Without valid `sentry-trace` the callback runs in a new trace.
Root spans started in the callback join the trace: the caller's span is
their parent and its sampling decision theirs. Errors
captured in the callback belong to the trace, too. Returns the callback's
result and rethrows its exceptions.

Requests of the framework integrations do this on their own.

## get\_traceparent, get\_baggage

    my $sentry_trace = Sentry::SDK->get_traceparent;
    my $baggage = Sentry::SDK->get_baggage;

The values of the `sentry-trace` and `baggage` headers that continue the
current trace: of the active span while tracing is enabled, else of the
trace of the isolation scope. For custom clients and messages, or the
meta tags of a browser SDK (`<meta name="sentry-trace">` and
`<meta name="baggage">`). `undef` without client.

## flush

    my $all_sent = Sentry::SDK->flush($timeout);

Sends what is pending within `$timeout` seconds (default:
["shutdown\_timeout"](#shutdown_timeout)): the logs, metrics and spans the client buffers, the
events held back during a request, the client reports, and the events sent
in the background, by the sender process or by [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop). It takes
no longer than `$timeout`, as the
[spec](https://develop.sentry.dev/sdk/foundations/client/#client-lifecycle)
demands: what it leaves no time for waits for the next flush, or the exit.
Returns whether all of them were sent (or dropped, e.g. by rate limits,
which client reports count). This happens automatically when the process
exits normally.

`flush` runs the event loop to wait for background requests, i.e. other
events of the loop are processed meanwhile; at exit, callbacks of timers
and requests of the application no longer run (see
[Sentry::Integration::MojoIOLoop](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoIOLoop)). It can't wait while the loop is
running (inside a callback) and returns false immediately if events are
pending then. A forked child does not wait for events of its parent. Events
are sent in the background only once the loop has iterated in the current
process (or the Mojolicious plugin dispatches a request), so that a child
forked inside a running loop, which inherits its "running" state, does not
lose them.

## close

    Sentry::SDK->close($timeout);

Like ["flush"](#flush), but disables the client afterwards: nothing is captured
anymore until the next ["init"](#init).

## capture\_check\_in

    my $check_in_id = Sentry::SDK->capture_check_in(
      { monitor_slug => 'nightly-report', status => 'in_progress' },
      \%monitor_config,
    );
    ...;
    Sentry::SDK->capture_check_in({
      monitor_slug => 'nightly-report',
      check_in_id => $check_in_id,
      status => 'ok', # or 'error'
      duration => $seconds,
    });

Sends a check-in (see ["CRON MONITORING"](#cron-monitoring)) and returns its id (a new
one unless given), or `undef` if it was not sent, e.g. without DSN. The
optional monitor configuration, best sent with `in_progress` only, has
the keys of
[monitor\_config](https://develop.sentry.dev/sdk/telemetry/check-ins/#monitor-configuration-payload):
`schedule` (required: `{ type => 'crontab', value => '0 2 * * *' }`
or `{ type => 'interval', value => 2, unit => 'hour' }`, units
`year`, `month`, `week`, `day`, `hour`, `minute`), `checkin_margin`
and `max_runtime` (minutes), `failure_issue_threshold` and
`recovery_threshold` (check-ins), `timezone` (e.g. `Europe/Berlin`)
and `owner` (e.g. `team:backend`). The interval, `checkin_margin`,
`max_runtime` and the thresholds are positive numbers, fractions are
rounded up to the whole numbers Sentry takes.

Mistakes are reported, naming the caller, also without DSN, but do not
die. An invalid check-in is not sent. A mistake in the monitor
configuration costs only the mistaken key, or the whole configuration
without valid schedule: the check-in is sent anyway, so that Sentry does
not report the job as missed. `trace_id` is set by the SDK.

## monitor

    my $result = Sentry::SDK->monitor(
      $monitor_slug,
      sub { ... },
      \%monitor_config,
    );

Checks in `in_progress` (with the optional monitor configuration, see
["capture\_check\_in"](#capture_check_in)), runs the code, then checks in `ok`, or `error` if
the code died or exited with an error status, with the duration. Invalid
arguments only cost the check-ins (with a warning, see
["capture\_check\_in"](#capture_check_in)): the code runs anyway. Returns what the code returns
(in the context of the call); what it dies with passes unchanged, without
being caught.

## start\_session, end\_session

    Sentry::SDK->end_session; # e.g. before a long idle phase
    Sentry::SDK->start_session;

End the session of the program (as `exited`, or as `unhandled` after an
unhandled error; one that crashed has ended already) and start a new one,
ending the current one first. For long running programs whose work comes in
phases, see ["RELEASE HEALTH"](#release-health); ["init"](#init) starts the first one.

# PUBLIC API

What applications may use, and what changes incompatibly only with a new
major version, is what the documentation of these modules describes:

- this module, [Sentry::SDK::Version](https://metacpan.org/pod/Sentry%3A%3ASDK%3A%3AVersion), [Sentry::SDK::Auto](https://metacpan.org/pod/Sentry%3A%3ASDK%3A%3AAuto) and the plugins
[Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK), [CGI::Application::Plugin::Sentry](https://metacpan.org/pod/CGI%3A%3AApplication%3A%3APlugin%3A%3ASentry) and
[Plack::Middleware::SentrySDK](https://metacpan.org/pod/Plack%3A%3AMiddleware%3A%3ASentrySDK);
- the classes applications get from the SDK or hand to it:
[Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope), [Sentry::Scope::Context](https://metacpan.org/pod/Sentry%3A%3AScope%3A%3AContext), [Sentry::Tracing::Span](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ASpan),
[Sentry::Tracing::NoopSpan](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ANoopSpan), [Sentry::Client](https://metacpan.org/pod/Sentry%3A%3AClient), [Sentry::Client::NoOp](https://metacpan.org/pod/Sentry%3A%3AClient%3A%3ANoOp),
[Sentry::Options](https://metacpan.org/pod/Sentry%3A%3AOptions), [Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber), [Sentry::Attachment](https://metacpan.org/pod/Sentry%3A%3AAttachment),
[Sentry::LogEntry](https://metacpan.org/pod/Sentry%3A%3ALogEntry), [Sentry::FeatureFlags](https://metacpan.org/pod/Sentry%3A%3AFeatureFlags), [Sentry::Logs](https://metacpan.org/pod/Sentry%3A%3ALogs),
[Sentry::Metrics](https://metacpan.org/pod/Sentry%3A%3AMetrics), [Sentry::Severity](https://metacpan.org/pod/Sentry%3A%3ASeverity), [Sentry::Unit](https://metacpan.org/pod/Sentry%3A%3AUnit), [Sentry::Env](https://metacpan.org/pod/Sentry%3A%3AEnv),
[Sentry::DSN](https://metacpan.org/pod/Sentry%3A%3ADSN), [Sentry::Result](https://metacpan.org/pod/Sentry%3A%3AResult), [Sentry::Envelope](https://metacpan.org/pod/Sentry%3A%3AEnvelope),
[Sentry::Envelope::Item](https://metacpan.org/pod/Sentry%3A%3AEnvelope%3A%3AItem) and the
transports [Sentry::Transport](https://metacpan.org/pod/Sentry%3A%3ATransport), [Sentry::Transport::Http](https://metacpan.org/pod/Sentry%3A%3ATransport%3A%3AHttp) and
[Sentry::Transport::Memory](https://metacpan.org/pod/Sentry%3A%3ATransport%3A%3AMemory);
- the integrations (`Sentry::Integration::*`, see ["INTEGRATIONS"](#integrations)) and
what custom integrations are built with: [Sentry::Integration::Base](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ABase),
[Sentry::Integration::Logging](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALogging), [Sentry::Instrumentation](https://metacpan.org/pod/Sentry%3A%3AInstrumentation) and the
modules under it (`Sentry::Instrumentation::*`);
- [Sentry::Test](https://metacpan.org/pod/Sentry%3A%3ATest), [Sentry::Test::Clock](https://metacpan.org/pod/Sentry%3A%3ATest%3A%3AClock), [Sentry::Test::Ids](https://metacpan.org/pod/Sentry%3A%3ATest%3A%3AIds) and
[Sentry::Test::Server](https://metacpan.org/pod/Sentry%3A%3ATest%3A%3AServer), for the tests of applications;
- the options of ["init"](#init) and the environment variables they document.

Everything under `Sentry::Internal::` is internal: it may change in any
release, and PAUSE does not index it. Methods and functions whose names
start with an underscore are internal wherever they are.

# AUTHOR

Philipp Busse <pmb@heise.de>

# COPYRIGHT

Copyright 2021- Philipp Busse

# LICENSE

This library is free software; you can redistribute it and/or modify
it under the same terms as Perl itself.

# SEE ALSO

[Sentry::SDK::Manual](https://metacpan.org/pod/Sentry%3A%3ASDK%3A%3AManual),
[Sentry's documentation](https://docs.sentry.io),
[Sentry's SDK development guide](https://develop.sentry.dev/sdk/).
