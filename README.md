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

Captures errors and messages and records performance data (transactions)
and sends them to [Sentry](https://sentry.io).

# SCOPES

Data attached to events (tags, the user, contexts, extra data,
breadcrumbs, the active span) lives in scopes. Like the other Sentry SDKs
(see [Sentry's scope model](https://develop.sentry.dev/sdk/telemetry/scopes/)),
this SDK has three of them in effect at any time:

- global scope

    One per process. Data that applies to every event; the client lives here.

- isolation scope

    One per unit of work: a request (the framework plugins clone one for every
    request) or a job (["with\_isolation\_scope"](#with_isolation_scope)). ["set\_tag"](#set_tag), ["set\_user"](#set_user),
    ["add\_breadcrumb"](#add_breadcrumb), ["configure\_scope"](#configure_scope) etc. write here. It also holds the
    id of the last event (["last\_event\_id"](#last_event_id)) and the trace that errors outside
    of transactions are linked by.

- current scope

    One per block of code (["with\_scope"](#with_scope)). It holds the active span.

An event gets the data of all three, in the order global, isolation,
current: data of a later scope wins, and data given to the capture call
wins over all of them. Breadcrumbs of all three are combined in the order
they were added.

Switching scopes uses Perl's `local`: a block (["with\_scope"](#with_scope),
["with\_isolation\_scope"](#with_isolation_scope)) restores the previous scopes however it is
left, also by an exception.

Callbacks of non-blocking code run after the block that registered them has
been left. Callbacks of [Mojo::Promise](https://metacpan.org/pod/Mojo%3A%3APromise), [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) timers and
non-blocking [Mojo::UserAgent](https://metacpan.org/pod/Mojo%3A%3AUserAgent) requests take the scopes along (see
[Sentry::Integration::MojoIOLoop](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3AMojoIOLoop)); for others use
["bind\_scopes" in Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope#bind_scopes).

# FUNCTIONS

## init

    Sentry::SDK->init(\%options);

Initializes the Sentry SDK in your app. The following options are provided:

Calling `init` again replaces the client; the previous one is flushed
and closed.

### dsn

The DSN tells the SDK where to send the events. If this value is not provided, the SDK will try to read it from the `SENTRY_DSN` environment variable. If that variable also does not exist, the SDK will just not send any events.

### release

Sets the release. Defaults to the `SENTRY_RELEASE` environment variable.

### environment

Sets the environment, a freeform string. A release can be associated with more than one environment to separate them in the UI (think staging vs prod or similar).

Defaults to the `SENTRY_ENVIRONMENT` environment variable, or `production` if it is not set.

### traces\_sample\_rate

A number between 0 and 1, controlling the percentage chance a given transaction will be sent to Sentry. (0 represents 0% while 1 represents 100%.) Applies equally to all transactions created in the app. This must be defined to enable tracing.

### send\_default\_pii

Set to a true value to send personal data with request data: cookies, the
`Cookie` header, forwarding headers with client IPs, the headers with which
authenticating proxies pass on the user (e.g. `X-Forwarded-User`,
`X-Amzn-Oidc-Data`) and `REMOTE_ADDR`; and the ids and tokens in the keys
of cache and Redis spans and breadcrumbs (e.g. session ids), which are `*`
without. Disabled by default. Credentials (authorization headers, and
parameters or headers whose names contain e.g. `password`, `secret`,
`token` or `session`) are always replaced by `[Filtered]`. Of the process
environment only `SERVER_NAME` and `SERVER_PORT` (and `REMOTE_ADDR` with
this option) are sent.

### denylist

    Sentry::SDK->init({ denylist => ['customer_id', qr/\Ainternal-/i] });

Further names of parameters, headers, cookies and keys whose values are
always replaced by `[Filtered]`, in addition to the built-in list (see
[Sentry::DataScrubber](https://metacpan.org/pod/Sentry%3A%3ADataScrubber)):
in the request data, `extra`, `user` and the data of breadcrumbs and spans,
also those the application sets; not in contexts and tags, as in
sentry-python. Strings match names equal to them apart from case and
separators, regexes are matched against the name. The session cookie of
[Mojolicious::Plugin::SentrySDK](https://metacpan.org/pod/Mojolicious%3A%3APlugin%3A%3ASentrySDK)
is filtered automatically.

### max\_request\_body\_size

How much of a request body (form parameters) to send: `never`, `small`
(up to 1000 bytes), `medium` (up to 10000 bytes, default) or `always`.
Bodies above the limit are left out entirely.

### record\_sql\_params

Set to a true value to record the bind values of SQL statements in
breadcrumbs and spans of the DBI integration. Disabled by default, as bind
values may contain credentials or personal data. Useful while debugging an
issue.

### trace\_propagation\_targets

    Sentry::SDK->init({
      trace_propagation_targets => ['api.example.com', qr{^https://internal\.}],
    });

The outgoing HTTP integrations add a `sentry-trace` header to requests made
inside a transaction, so that the receiving service can continue the trace.
This option limits that header to URLs matching one of the given targets. A
string is either a host (`api.example.com`, case-insensitive) or a URL
prefix (`https://example.com/api`). A prefix matches URLs with the same
scheme, host and port whose path is the prefix's path or below it
(`/api/v1`, not `/apis`). A regex is matched against the whole URL. By
default, the header is added to all requests.

Unlike in some other Sentry SDKs, strings are no substrings: as substring,
`api.example.com` would also match
`https://elsewhere.example/?api.example.com` and send trace ids to a third
party. Use a regex for other matches.

### project\_root

    Sentry::SDK->init({ project_root => '/srv/my-app' });

The application's directory: stack trace frames of files below it are
application code, and their file names are sent relative to it. Defaults
to the working directory at `init`; the Mojolicious plugin defaults it to
the application's home.

### http\_proxy, https\_proxy

    Sentry::SDK->init({ https_proxy => 'http://proxy.example.com:3128' });

The HTTP proxy to send through, as with sentry-python: an https DSN uses
`https_proxy`, else `http_proxy`; a plain http DSN uses `http_proxy`.
An empty string means no proxy. Unset, the proxy comes from the environment
of the DSN's scheme: `https_proxy` or `HTTPS_PROXY`, `http_proxy` or
`HTTP_PROXY`, then `all_proxy` or `ALL_PROXY`, unless `no_proxy` or
`NO_PROXY` lists the Sentry host. In CGI requests clients can set
`HTTP_PROXY`, so `CGI_HTTP_PROXY` takes its place, as in
[HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny); on Windows, whose
environment ignores case, also that of `http_proxy`.
Only `http://` proxies are supported; others are ignored with a warning.

### ca\_certs

    Sentry::SDK->init({ ca_certs => '/etc/ssl/my-ca.pem' });

A file of the certificates to trust for an https DSN, e.g. of the
certificate authority of a self-hosted Sentry. Defaults to the certificates
[IO::Socket::SSL](https://metacpan.org/pod/IO%3A%3ASocket%3A%3ASSL) uses: `SSL_CERT_FILE` or `SSL_CERT_DIR`, else those of
OpenSSL, else [Mozilla::CA](https://metacpan.org/pod/Mozilla%3A%3ACA). If that is only a directory, sending without
a running [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop) (with [HTTP::Tiny](https://metacpan.org/pod/HTTP%3A%3ATiny)) also trusts a bundle file:
Mozilla::CA or the system's. Certificates are always verified.

### server\_name

The name of the host, sent with every event. Defaults to the host name.

### sample\_rate

A number between 0 and 1: the share of error and message events that is
sent. Defaults to 1 (all). Transactions are sampled with
["traces\_sample\_rate"](#traces_sample_rate).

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
precedence.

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
`$hint->{original_exception}` holds the captured exception.

`$event->{contexts}{trace}{dynamic_sampling_context}` is internal: the
SDK moves it into the envelope header after the callback. A callback that
replaces `$event->{contexts}{trace}` should keep it.

### before\_send\_transaction

    Sentry::SDK->init({
      before_send_transaction => sub ($transaction, $hint) {
        return undef if $transaction->{transaction} eq '/metrics';
        return $transaction;
      },
    });

Like ["before\_send"](#before_send), but for transactions.

### ignore\_errors

    Sentry::SDK->init({
      ignore_errors => ['My::NotFound', qr/^Client closed connection/],
    });

Exceptions to drop: a string is a class name, matching exceptions of that
class and its subclasses (or, for exceptions that are no objects, the
reference type, e.g. `HASH`); a regex is matched against the exception
message.

### ignore\_transactions

    Sentry::SDK->init({
      ignore_transactions => ['/health', qr{^GET /static/}],
    });

Transactions to drop by name. As in other Sentry SDKs, strings are regexes
matching the end of the name (`/health` drops `GET /health`); pass
`qr//` objects for other matches.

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
errors and messages, not to transactions.

### max\_spans

The maximum number of child spans recorded per transaction, default 1000.
Further spans work, but are not sent.

### max\_value\_length

Strings in events are cut after this many characters, default 8192:
messages, exception values, breadcrumbs (e.g. SQL statements), span
descriptions and data, request data (e.g. header values), contexts, extra
data and the user. 0 disables the limit, except for exception values,
which are always cut at 65,536 characters. Tag values are always limited
to 200 characters.

### normalize\_depth and normalize\_max\_breadth

Limits for the data of contexts, extra, user, request and breadcrumbs:
structures deeper than `normalize_depth` levels (default 10) are replaced by
`[Object]` or `[Array]`, only the first `normalize_max_breadth` (default
1000) keys or items are kept. Reference cycles are broken, objects are sent
as the result of their `TO_JSON` method or as string.

### attach\_stacktrace

Messages (["capture\_message"](#capture_message)) get the stack trace of the place they were
captured at, and so do exceptions that carry no stack trace of their own and
were not seen by the die handler integration. Enabled by default. Sentry
groups such events by their stack trace; set to 0 to send messages without
one.

### include\_source\_context

Stack trace frames carry the surrounding lines of source code. Enabled by
default. Only Perl files (`.pm`, `.pl`, `.t`, `.cgi`, `.fcgi`,
`.psgi`, `.plx`, and files without extension starting with a `perl`
shebang line) and templates (`.ep`, `.mt`, `.tt`, `.tt2`, `.tmpl`,
`.tx`) of up to 1 MB are read; file names in stack traces can be set by
code (`#line`) and must not make the SDK send arbitrary files. Set to 0 to
send no source code to Sentry.

### integrations

    Sentry::SDK->init({
      integrations => [My::Integration->new],
    });

Adds custom integrations and configures the default ones: an instance of a
default integration class replaces the default instance.

    Sentry::SDK->init({
      integrations => [Sentry::Integration::DBI->new(breadcrumbs => 0)],
    });

Integrations instrument a module once it is loaded, regardless of whether it
is loaded before or after `init`. They never load modules themselves.

### default\_integrations

    Sentry::SDK->init({ default_integrations => 0 });

Set to a false value to skip the integrations that are enabled by default
(die handler, DBI, Redis, Cache::Memcached, Mojo::UserAgent, Mojo::Template,
Template Toolkit, LWP::UserAgent, Mojo::IOLoop, CGI::Application, mod_perl,
FastCGI; Mojo::Log and Log::Log4perl, see [Sentry::Integration::Logging](https://metacpan.org/pod/Sentry%3A%3AIntegration%3A%3ALogging)). Custom `integrations` are enabled nevertheless.

Integrations patch code process-wide and only once, but a patched call is
only recorded while the current client has the integration enabled. An
`init` with other integration options therefore takes effect.

### transport

    Sentry::SDK->init({ transport => Sentry::Transport::Memory->new });

The [Sentry::Transport](https://metacpan.org/pod/Sentry%3A%3ATransport) that delivers the envelopes: an instance, or the
name of a class, which is loaded and created with `from_options`. Defaults
to [Sentry::Transport::Http](https://metacpan.org/pod/Sentry%3A%3ATransport%3A%3AHttp). With a transport given, the SDK captures
events also without ["dsn"](#dsn), e.g. into [Sentry::Transport::Memory](https://metacpan.org/pod/Sentry%3A%3ATransport%3A%3AMemory) in tests.

### debug

Enables debug printing of all contexts to STDERR.

Debug printing can also be enabled with the `SENTRY_DEBUG` environment
variable: `SENTRY_DEBUG=1` enables all contexts, a comma separated list of
context names only the matching ones, `*` works as wildcard
(e.g. `SENTRY_DEBUG=Tracing,Sentry::Transport::*`). The `debug` option
takes precedence and enables all contexts.

## add\_breadcrumb

    Sentry::SDK->add_breadcrumb({
      category => "auth",
      message => "Authenticated user " . user->{email},
      level => Sentry::Severity->Info,
    });

    Sentry::SDK->add_breadcrumb(\%breadcrumb, \%hint);

Adds the breadcrumb to the isolation scope. The optional hint is passed to
["before\_breadcrumb"](#before_breadcrumb).

You can manually add breadcrumbs whenever something interesting happens. For example, you might manually record a breadcrumb if the user authenticates or another state change happens.

## capture\_exception

    eval {
      $app->run();
    };
    if ($@) {
      Sentry::SDK->capture_exception($@);
    }

You can pass an error object to capture\_exception() to get it captured as event. It's possible to throw strings as errors.

Stack traces are taken from the exception if it carries one: Mojo::Exception,
Exception::Class, Throwable with StackTrace::Auto and others providing a
[Devel::StackTrace](https://metacpan.org/pod/Devel%3A%3AStackTrace) via `trace` or `stack_trace`. String exceptions get the
stack trace recorded by the die handler integration, others the one of the
`capture_exception` call (see ["attach\_stacktrace"](#attach_stacktrace)). Exceptions found via
`cause`, `previous` or `previous_exception` are reported as chained
exceptions.

All `capture_*` functions return the id of the event, or `undef` if it
was not sent (no DSN, dropped by sampling, ["ignore\_errors"](#ignore_errors),
["before\_send"](#before_send) or an event processor, or an error inside the SDK).

## last\_event\_id

    my $event_id = Sentry::SDK->last_event_id;

The id of the last error or message event sent in the current isolation
scope (i.e. by this request; transactions don't count), e.g. to show it to
the user. `undef` if none was sent.

## capture\_message

    Sentry::SDK->capture_message("Something went wrong");

Another common operation is to capture a bare message. A message is textual information that should be sent to Sentry. Typically messages are not emitted, but they can be useful for some teams.

## capture\_event

    Sentry::SDK->capture_event(\%data);

Captures a manually created event and sends it to Sentry.

## configure\_scope

    Sentry::SDK->configure_scope(sub ($scope) {
      $scope->set_tag(foo => "bar");
      $scope->set_user({id => 1, email => "john.doe@example.com"});
    });

Passes the isolation scope to the callback, i.e. the data applies to
the whole request or job, not only to the innermost ["with\_scope"](#with_scope) block.
See ["SCOPES"](#scopes) and [Sentry::Scope](https://metacpan.org/pod/Sentry%3A%3AScope).

## set\_tag, set\_tags

    Sentry::SDK->set_tag(page_locale => 'de-at');
    Sentry::SDK->set_tags({ page_locale => 'de-at', tenant => 'acme' });

Sets tags on the isolation scope. Tags are indexed by Sentry and can be
searched and filtered by.

## set\_extra, set\_extras

    Sentry::SDK->set_extra(order => { id => 42, items => 3 });
    Sentry::SDK->set_extras({ order => { id => 42 }, cart => [...] });

Sets additional data on the isolation scope. It is not indexed.

## set\_context

    Sentry::SDK->set_context(character => { name => 'Mighty Fighter', level => 19 });
    Sentry::SDK->set_context(character => undef);    # removes it

Sets (or, with `undef`, removes) a named context on the isolation scope.

## set\_user

    Sentry::SDK->set_user({ id => 42, username => 'jane' });

Sets the user on the isolation scope. Mind your privacy obligations.

## set\_level

    Sentry::SDK->set_level(Sentry::Severity->Warning);

Sets the level of all events captured in the isolation scope.

## with\_scope

    Sentry::SDK->with_scope(sub ($scope) {
      $scope->set_tag(batch => $batch_id);
      Sentry::SDK->capture_message('batch failed');
    });

Runs the callback with a clone of the current scope as current
scope, so that changes don't outlive the callback. Returns the callback's
result and rethrows its exceptions.

Top-level functions such as ["set\_tag"](#set_tag) write to the isolation scope, so
their data outlives the block; change the scope given to the callback
instead.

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
without DSN it is a [Sentry::Client::NoOp](https://metacpan.org/pod/Sentry%3A%3AClient%3A%3ANoOp), which sends nothing.

## get\_current\_span

    my $span = Sentry::SDK->get_current_span;
    my $child = $span && $span->start_child({ op => 'task' });

The span (or transaction) of the current scope, else of the isolation or
global scope, if any.

## start\_transaction

    my $transaction = Sentry::SDK->start_transaction({
      name => 'MyScript',
      op => 'http.server',
    });

    Sentry::SDK->get_current_scope->set_span($transaction);

    # ...

    $transaction->set_http_status(200);
    $transaction->finish();

Is needed for recording tracing information. Transactions are usually handled by the respective framework integration. See [Sentry::Tracing::Transaction](https://metacpan.org/pod/Sentry%3A%3ATracing%3A%3ATransaction).

## flush

    my $all_sent = Sentry::SDK->flush($timeout);

Inside a running [Mojo::IOLoop](https://metacpan.org/pod/Mojo%3A%3AIOLoop), events are sent in the background. `flush`
waits up to `$timeout` seconds (default: 2) until all of them are sent and
returns whether that succeeded. Pending events are flushed automatically when
the process exits normally.

`flush` runs the event loop to wait, i.e. other events of the loop are
processed meanwhile. It can't wait while the loop is running (inside a
callback) and returns false immediately if events are pending then. A forked
child does not wait for events of its parent. Events are sent in the
background only once the loop has iterated in the current process, so that a
child forked inside a running loop, which inherits its "running" state, does
not lose them.

## close

    Sentry::SDK->close($timeout);

Like ["flush"](#flush), but disables the client afterwards: nothing is captured
anymore until the next ["init"](#init).

# AUTHOR

Philipp Busse <pmb@heise.de>

# COPYRIGHT

Copyright 2021- Philipp Busse

# LICENSE

This library is free software; you can redistribute it and/or modify
it under the same terms as Perl itself.

# SEE ALSO
