<div align="center">

# Sentry::SDK

**Errors, traces, logs and metrics from Perl applications to Sentry, built to Sentry's SDK specification.**

[![CI](https://github.com/heiseonline/perl-sentry-sdk/actions/workflows/ci.yml/badge.svg)](https://github.com/heiseonline/perl-sentry-sdk/actions/workflows/ci.yml)
[![CPAN](https://img.shields.io/cpan/v/Sentry-SDK?label=CPAN)](https://metacpan.org/dist/Sentry-SDK)
[![Perl](https://img.shields.io/badge/perl-5.30%2B-39457E)](#compatibility)
[![License](https://img.shields.io/cpan/l/Sentry-SDK)](../LICENSE)

[Quick start](#quick-start) · [What you get](#what-you-get) · [Integrations](#integrations) · [Recipes](#recipes) · [Privacy](#privacy-by-default) · [SDK spec](#follows-sentrys-sdk-specification) · [Manual](https://metacpan.org/pod/Sentry::SDK::Manual) · [Upgrading from 1.x](../MIGRATION.md) · [API reference](https://metacpan.org/pod/Sentry::SDK)

<img src="images/error.png" width="820" alt="An unhandled exception in Sentry: the stack trace of a Perl module with source context and the local variables of the frame, a password among them filtered">

<sub>An unhandled exception from a Perl module: source context and the local variables of the frame, the password filtered.</sub>

</div>

---

## Why Sentry::SDK

- **Errors with context.** Chained exceptions, stack traces with source context, breadcrumbs from SQL, HTTP and logging, and the request that failed. Exceptions nobody catches are reported, too.
- **Tracing.** Spans for requests, database queries, caches, HTTP calls and templates, streamed in batches per trace as they end. Requests continue the trace of incoming `sentry-trace` and `baggage` headers, outgoing requests carry them on.
- **Correct under concurrency.** Every request gets its own scope, also across [`Mojo::Promise`](https://metacpan.org/pod/Mojo::Promise), timers and non-blocking HTTP callbacks.
- **Private by default.** Request data leaves out cookies, client IPs and the process environment unless you enable `send_default_pii` (or set `SENTRY_SEND_DEFAULT_PII=1`, e.g. for one application of a host). Credentials and session cookies the SDK collects are always filtered.
- **Never in the way.** Workers of PSGI and FastCGI servers hand their events to a sender process, Mojolicious sends in the background of its event loop, CGI::Application and mod_perl after the response, scripts with a 2-second limit. An integration that doesn't fit your versions switches itself off instead of breaking your app. Invalid option values make `init` die, so that a typo cannot send what it was meant to keep back; the CGI::Application plugin, which initializes at the first request, then serves requests without Sentry and logs why.
- **Built to the spec.** The behaviour follows Sentry's [SDK specification](https://develop.sentry.dev/sdk/). A [manifest](../sentry-spec-compliance.json) declares what is fully implemented, and the few deliberate deviations are [listed with their reasons](#follows-sentrys-sdk-specification).
- **Small footprint.** At runtime the core needs Perl core modules plus [`IO::Socket::SSL`](https://metacpan.org/pod/IO::Socket::SSL) for https. [`Mojolicious`](https://metacpan.org/pod/Mojolicious) is optional.

## Quick start

```sh
cpanm Sentry::SDK
```

The DSN, release and environment come from the environment variables `SENTRY_DSN`, `SENTRY_RELEASE` and `SENTRY_ENVIRONMENT`, or from the options.

<details open>
<summary><b>Mojolicious</b></summary>

```perl
plugin SentrySDK => { traces_sample_rate => 0.2 };
```

Register it before other plugins. Behind a reverse proxy, start the server with `-p` (or set `MOJO_REVERSE_PROXY` or `trusted_proxies`), so that request URLs and client addresses are right: the SDK does not trust `X-Forwarded-*` headers itself.

</details>

<details>
<summary><b>CGI::Application</b></summary>

```perl
package My::App;
use parent 'CGI::Application';
use CGI::Application::Plugin::Sentry;
```

That's all. Options go into the application parameter `sentry_options`:

```perl
sub cgiapp_init ($self) {
  $self->param(sentry_options => { traces_sample_rate => 0.2 });
}
```

</details>

<details>
<summary><b>Plack / PSGI</b></summary>

```perl
# app.psgi
use Plack::Builder;

builder {
  enable 'SentrySDK', traces_sample_rate => 0.2;
  $app;
};
```

Every request gets a root span; under Starman and other preforking servers, a sender process per worker sends the events.

</details>

<details>
<summary><b>mod_perl 2</b></summary>

```apache
# httpd.conf: mod_perl hides the environment from Perl unless passed
PerlPassEnv SENTRY_DSN
PerlPassEnv SENTRY_RELEASE
PerlPassEnv SENTRY_ENVIRONMENT
PerlPostConfigRequire /path/to/startup.pl
```

```perl
# startup.pl
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 0.2 });
```

Every request of the server gets a root span, whatever handles it: [`ModPerl::Registry`](https://metacpan.org/pod/ModPerl::Registry) and [`ModPerl::PerlRun`](https://metacpan.org/pod/ModPerl::PerlRun) scripts, your own handlers, and [`CGI::Application`](https://metacpan.org/pod/CGI::Application) applications without the plugin. Events are sent in the cleanup phase, after the response.

</details>

<details>
<summary><b>FastCGI</b></summary>

```perl
use CGI::Fast;
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 0.2 });

while (my $q = CGI::Fast->new) { ... }
```

Every request of the loop gets its own scopes and a root span, with [`FCGI`](https://metacpan.org/pod/FCGI) or [`CGI::Fast`](https://metacpan.org/pod/CGI::Fast).

</details>

<details>
<summary><b>Scripts and cron jobs</b></summary>

```perl
use Sentry::SDK;

Sentry::SDK->init;

eval { run_import(); 1 } or Sentry::SDK->capture_exception($@);
```

Exceptions nobody catches are reported as well. Without changing the script, [`Sentry::SDK::Auto`](https://metacpan.org/pod/Sentry::SDK::Auto) initializes the SDK from the environment:

```sh
SENTRY_DSN=... perl -MSentry::SDK::Auto import.pl
# or for every perl process: export PERL5OPT=-MSentry::SDK::Auto
```

</details>

Then add context wherever it helps:

```perl
Sentry::SDK->set_user({ id => $user->id });
Sentry::SDK->set_tag(tenant => $tenant);
Sentry::SDK->add_breadcrumb({ category => 'cart', message => 'item added' });
```

The [manual](https://metacpan.org/pod/Sentry::SDK::Manual) covers each kind of application in detail, and tracing, filtering, privacy, testing and troubleshooting.

## What you get

<p align="center">
  <img src="images/trace.png" alt="The waterfall of one request in Sentry: the frontend calls three backend services over HTTP, one of them calls a fourth; each service's request carries its own database, Redis, cache and template spans">
  <br>
  <sub>One request across four services: each HTTP call continues the trace in the next service, with its own database, Redis, cache and template spans.</sub>
</p>

<table>
<tr>
<td width="50%" valign="top"><img src="images/breadcrumbs.png" alt="The breadcrumbs of the error at the top in Sentry: log messages of the application, an HTTP call with method and status, and an SQL query, newest first"></td>
<td width="50%" valign="top"><img src="images/trace-span.png" alt="A trace across two services in Sentry: the frontend request with the error, its HTTP call to the backend and the backend's own request and query spans; the details of the HTTP call open beside it"></td>
</tr>
<tr>
<td valign="top"><sub>The breadcrumbs of the error at the top: logs, HTTP calls and queries that led to it.</sub></td>
<td valign="top"><sub>The same error in its trace: the backend request continues the frontend's trace.</sub></td>
</tr>
</table>

| | |
|---|---|
| **Errors** | uncaught exceptions; strings, [`Exception::Class`](https://metacpan.org/pod/Exception::Class), [`Throwable`](https://metacpan.org/pod/Throwable), [`Mojo::Exception`](https://metacpan.org/pod/Mojo::Exception) and other objects with their stack traces; chained causes, mechanism, source context, local variables (with [`PadWalker`](https://metacpan.org/pod/PadWalker)); `ignore_errors`, `sample_rate`, `before_send` |
| **Tracing** | a root span per request or job; spans for databases, caches, HTTP, templates, subprocesses and `functions_to_trace`; your own spans with `start_span` ([`Sentry::Tracing::Span`](https://metacpan.org/pod/Sentry::Tracing::Span)); `traces_sample_rate`, `traces_sampler`, `ignore_spans`, `before_send_span`, `ignore_current_request` |
| **Distributed tracing** | incoming and outgoing `sentry-trace` and `baggage`, W3C `traceparent` for OpenTelemetry services (`propagate_traceparent`), `continue_trace` for job queues, `SENTRY_TRACE` / `SENTRY_BAGGAGE` for child processes, `trace_propagation_targets` |
| **Release health** | sessions of requests and program runs, crash-free rates per release (with `release` set) |
| **Crons** | check-ins of cron jobs with `monitor` or `capture_check_in`, monitors created from the code |
| **Logs and metrics** | structured logs with `Sentry::SDK->logger` (and, with `enable_logs`, what [`Mojo::Log`](https://metacpan.org/pod/Mojo::Log) and [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl) log); counters, gauges and distributions with `Sentry::SDK->metrics`; linked to the trace, sent in batches |
| **User feedback and attachments** | `capture_feedback` linked to the error a user saw; files attached to the events of a scope |
| **Context** | request data, user, tags, contexts, breadcrumbs (also from [`Mojo::Log`](https://metacpan.org/pod/Mojo::Log) and [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl)), feature flags evaluated (`add_feature_flag`), release and environment |
| **Delivery** | sender process for persistent workers, rate limits, backoff, fewer traces while Sentry is slow or rate-limits (`enable_backpressure_handling`), client reports, gzip for large envelopes, proxies |

### More than a failed span

An error in Sentry is not a span with an error status and a stack trace as text. It is an issue with the code, the variables and the people behind it.

<p align="center">
  <img src="images/error-issues.png" alt="The issue list in Sentry: Perl exceptions such as My::Shop::PaymentDeclined, Template::Exception and Mojo::Exception, each grouped into one issue with its trend, number of events and users affected, marked unhandled and escalating">
  <br>
  <sub>The same error a thousand times is one issue, counted, with the users it hit and whether it is getting worse.</sub>
</p>

<p align="center">
  <img src="images/error-frames.png" alt="A Perl stack trace in Sentry with the top frame collapsed and the two frames below it expanded, each with its own source lines and local variables such as $discount, $provider and the $order hash">
  <br>
  <sub>Every frame opens to its own source and local variables, not only the one that died.</sub>
</p>

<table>
<tr>
<td width="50%" valign="top"><img src="images/error-template.png" alt="A Mojo::Exception in Sentry whose top frame is line 2 of the template coupon.html.ep, followed by the log line and the trace of the request"></td>
<td width="50%" valign="top"><img src="images/error-feedback.png" alt="User feedback in Sentry attached to an error: a customer's name, e-mail and message above the stack trace of the code that captured both"></td>
</tr>
<tr>
<td valign="top"><sub>An error in a template points to the template line, with the request's logs and trace beside it.</sub></td>
<td valign="top"><sub>What the user wrote, attached to the error they saw.</sub></td>
</tr>
</table>

### Releases, crons and logs

<table>
<tr>
<td width="50%" valign="top"><img src="images/release.png" alt="The release health of a release in Sentry: a crash-free session rate of 99.3 percent over an hour, adoption, and the new and unhandled issues of the release"></td>
<td width="50%" valign="top"><img src="images/cron.png" alt="A cron monitor in Sentry: an hour of check-ins of a job that runs every minute, green with two failed runs, and the check-ins with their durations below"></td>
</tr>
<tr>
<td valign="top"><sub>Crash-free sessions per release, from requests and program runs.</sub></td>
<td valign="top"><sub>Every run of a cron job checks in; a failed or missed run opens an issue.</sub></td>
</tr>
</table>

<p align="center">
  <img src="images/logs.png" width="820" alt="The logs of an application in Sentry: a count over an hour and an error log expanded with its logger, release, user and the trace and span it was logged in">
  <br>
  <sub>Logs from Mojo::Log, Log::Log4perl or the SDK's logger, each linked to the trace and span it was written in.</sub>
</p>

## Integrations

| Area | Integrations |
|---|---|
| Web | [`Mojolicious`](https://metacpan.org/pod/Mojolicious::Plugin::SentrySDK), [`CGI::Application`](https://metacpan.org/pod/CGI::Application::Plugin::Sentry), [`Plack`](https://metacpan.org/pod/Plack::Middleware::SentrySDK) / PSGI, [`FCGI`](https://metacpan.org/pod/Sentry::Integration::FCGI) / [`CGI::Fast`](https://metacpan.org/pod/CGI::Fast) (FastCGI), [`mod_perl2`](https://metacpan.org/pod/Sentry::Integration::ModPerl), [CGI scripts](https://metacpan.org/pod/Sentry::Integration::CGI), [`Net::Server`](https://metacpan.org/pod/Sentry::Integration::NetServer) (the parent of preforking servers, e.g. Starman's master) |
| Databases and caches | [`DBI`](https://metacpan.org/pod/Sentry::Integration::DBI), [`DBIx::Class`](https://metacpan.org/pod/Sentry::Integration::DBIxClass), [`MongoDB`](https://metacpan.org/pod/Sentry::Integration::MongoDB), [`Search::Elasticsearch`](https://metacpan.org/pod/Sentry::Integration::Elasticsearch), [`Net::LDAP`](https://metacpan.org/pod/Sentry::Integration::NetLDAP), [`Redis`](https://metacpan.org/pod/Sentry::Integration::Redis) / [`Redis::Fast`](https://metacpan.org/pod/Redis::Fast), [`Cache::Memcached`](https://metacpan.org/pod/Sentry::Integration::CacheMemcached) |
| HTTP and remote services | [`HTTP::Tiny`](https://metacpan.org/pod/Sentry::Integration::HttpTiny), [`LWP::UserAgent`](https://metacpan.org/pod/Sentry::Integration::LwpUserAgent) (incl. [`LWP::Simple`](https://metacpan.org/pod/LWP::Simple), [`WWW::Mechanize`](https://metacpan.org/pod/WWW::Mechanize)), [`Mojo::UserAgent`](https://metacpan.org/pod/Sentry::Integration::MojoUserAgent), [`AnyEvent::HTTP`](https://metacpan.org/pod/Sentry::Integration::AnyEventHTTP), [`GraphQL::Client`](https://metacpan.org/pod/Sentry::Integration::GraphQLClient), [`SOAP::Lite`](https://metacpan.org/pod/Sentry::Integration::SoapLite), [`Net::Amazon::S3`](https://metacpan.org/pod/Sentry::Integration::NetAmazonS3), [`Net::APNS::Simple`](https://metacpan.org/pod/Sentry::Integration::NetApnsSimple) |
| Mail and file transfer | [`Net::SMTP`](https://metacpan.org/pod/Sentry::Integration::NetSMTP), [`MIME::Lite`](https://metacpan.org/pod/Sentry::Integration::MIMELite), [`Net::FTP`](https://metacpan.org/pod/Sentry::Integration::NetFTP) |
| Templates | [`Mojo::Template`](https://metacpan.org/pod/Sentry::Integration::MojoTemplate), [`Template`](https://metacpan.org/pod/Sentry::Integration::TemplateToolkit) (Template Toolkit), [`HTML::Template`](https://metacpan.org/pod/Sentry::Integration::HTMLTemplate), [`HTML::Template::Pro`](https://metacpan.org/pod/Sentry::Integration::HTMLTemplatePro), [`XML::LibXSLT`](https://metacpan.org/pod/Sentry::Integration::LibXSLT) |
| Files and images | [`Image::Magick`](https://metacpan.org/pod/Sentry::Integration::ImageMagick) / `Graphics::Magick`, [`Archive::Zip`](https://metacpan.org/pod/Sentry::Integration::ArchiveZip) |
| Logging | [`Mojo::Log`](https://metacpan.org/pod/Sentry::Integration::MojoLog), [`Log::Log4perl`](https://metacpan.org/pod/Sentry::Integration::Log4perl) |
| Async | [`Mojo::IOLoop`](https://metacpan.org/pod/Sentry::Integration::MojoIOLoop), [`Mojo::Promise`](https://metacpan.org/pod/Mojo::Promise), [`Mojo::IOLoop::Subprocess`](https://metacpan.org/pod/Mojo::IOLoop::Subprocess), [`AnyEvent`](https://metacpan.org/pod/Sentry::Integration::AnyEvent), [`Future`](https://metacpan.org/pod/Sentry::Integration::Future) (incl. [`Future::AsyncAwait`](https://metacpan.org/pod/Future::AsyncAwait)), [`IO::Async`](https://metacpan.org/pod/Sentry::Integration::IOAsync), [`Coro`](https://metacpan.org/pod/Sentry::Integration::Coro) |
| Runtime | [uncaught exceptions](https://metacpan.org/pod/Sentry::Integration::DieHandler), [commands](https://metacpan.org/pod/Sentry::Integration::Subprocess) (backticks, [`IPC::Open3`](https://metacpan.org/pod/IPC::Open3), [`IPC::Cmd`](https://metacpan.org/pod/IPC::Cmd)), [`functions_to_trace`](https://metacpan.org/pod/Sentry::Integration::FunctionsToTrace) |

<p align="center">
  <img src="images/trace-integrations.png" alt="The waterfall of one request in Sentry: DBIx::Class queries, an XSLT template, a gzip subprocess, an FTP upload and the SMTP dialogue of a mail, each a span with its duration">
  <br>
  <sub>Integrations at work in one request: DBIx::Class, XML::LibXSLT, a subprocess, Net::FTP and the SMTP dialogue of MIME::Lite.</sub>
</p>

Integrations switch on automatically when your application loads the module; they never load or install it themselves. Each link leads to the integration's documentation; the [manual](https://metacpan.org/pod/Sentry::SDK::Manual#INTEGRATIONS) shows what each one records and masks. Their code, too, is loaded only once your application loads the module, which keeps the start of CGI scripts and workers short. Turn one off with `disabled_integrations`, or configure it by passing an instance in `integrations` (`use` the integration's class first).

## How it works

Where each option takes effect, from your code to Sentry:

```mermaid
flowchart LR
  scopes["<b>Scopes</b><br/>user, tags<br/>breadcrumbs<br/>contexts<br/>attributes"]

  subgraph events["Errors, messages and feedback"]
    direction LR
    e1["apply the scopes"] --> e2["event processors<br/>of the scopes, then global"] --> e3["ignore_errors"] --> e4["scrubbing"] --> e5["before_send<br/>before_send_feedback"] --> e6["sample_rate"]
  end

  subgraph spans["Spans"]
    direction LR
    s1["span starts<br/>traces_sampler<br/>ignore_spans"] --> s2["span ends<br/>before_send_span"] --> s3["buffer per trace"]
    s4["ignore_current_request"] -. "drops the request's spans" .-> s3
  end

  subgraph telemetry["Logs and metrics"]
    direction LR
    t2["before_send_log<br/>before_send_metric"] --> t3["batch"]
  end

  scopes -.-> e1
  scopes -.-> s2
  scopes -.-> t2
  e6 --> transport
  s3 --> transport
  t3 --> transport
  transport["<b>Transport</b><br/>rate limits<br/>retries<br/>in the background"] --> sentry[("Sentry")]
```

Data you set (user, tags, breadcrumbs, attributes) goes into **scopes**. The *global* scope holds what applies to the whole process, the *isolation* scope what belongs to one request or job (each web request gets its own, so nothing leaks into the next one), the *current* scope what belongs to one block of code, such as the active span. Errors get the data of all three; spans, logs and metrics the trace, the user and the attributes.

- **Errors and messages** pass the event processors, `ignore_errors`, `before_send` and `sample_rate` in this order; feedback skips `ignore_errors` and `sample_rate` and has `before_send_feedback`. A hook that dies drops the event, counted in the client reports.
- **Spans** are filtered when they start: `traces_sampler` decides for a root span (a request, a job), `ignore_spans` for any span. When a span ends, `before_send_span` can change it, then it waits in a buffer per trace. `ignore_current_request` is the way out for decisions taken later (see the [recipes](#recipes)).
- **Logs and metrics** pass `before_send_log` and `before_send_metric` and are sent in batches.

Scrubbing filters credentials and, without `send_default_pii`, personal data in what the SDK collects (see [Privacy](#privacy-by-default)). The transport sends without making the response wait: from a sender process, in the background of the event loop or after the response has gone out.

## Recipes

Each recipe is run by a test in [`xt/cookbook`](../xt/cookbook), so the code works as shown.

<details>
<summary><b>Attach the user and the tenant to every error</b></summary>

Errors should tell who was affected, without passing the user to every `capture_exception`. Set them once per request, in a hook that runs after the SDK's (Mojolicious shown; in [`CGI::Application`](https://metacpan.org/pod/CGI::Application), `cgiapp_prerun` is the place):

<!-- recipe: user-and-tenant -->
```perl
$app->hook(before_dispatch => sub ($c) {
  my $user = $c->session('user') or return;
  Sentry::SDK->set_user({ id => $user->{id} });
  Sentry::SDK->set_tag(tenant => $user->{tenant});
});
```

In Sentry, each issue shows how many users it affected, and you can search and filter by `tenant`. The next request starts without them.

More: [Scopes](https://metacpan.org/pod/Sentry::SDK::Manual#SCOPES) · [Event data in Sentry](https://docs.sentry.io/concepts/key-terms/enrich-data/)

</details>

<details>
<summary><b>Tag every error with the deployed version</b></summary>

Without a release, Sentry cannot tell whether an error is new in this deployment or was fixed in an older one. The deploy script sets the release from the commit it deploys, and the SDK reads it from the environment:

<!-- recipe: release-from-git -->
```sh
# In the deploy script, in the checkout that is deployed
export SENTRY_RELEASE="shop@$(git rev-parse --short=12 HEAD)"
```

Sentry shows in which release an issue first appeared, marks regressions, and gives the crash-free rate per release. Setting it at deploy time works where the deployed files have no `.git`.

More: [`release`](https://metacpan.org/pod/Sentry::SDK#release) · [Releases in Sentry](https://docs.sentry.io/product/releases/)

</details>

<details>
<summary><b>Don't trace health checks, bots and static files</b></summary>

Monitoring probes and crawlers fill the performance views and use up the span quota. `traces_sampler` sees the request before its root span starts and can return 0. For all others it returns `default_sample_rate`, the decision the SDK would take without a sampler: a request that continues a trace keeps its caller's decision, all others get the configured rate:

<!-- recipe: skip-health-checks -->
```perl
Sentry::SDK->init({
  traces_sample_rate => 0.2,
  traces_sampler     => sub ($context) {
    my $url    = $context->{'url.full'} // '';    # without the query
    my $agents = $context->{'http.request.header.user-agent'} // [];
    return 0 if $url =~ m{/health\z};
    return 0 if $url =~ m{\.(?:css|js|png|svg|ico)\z};
    return 0 if grep {/bot|crawler|spider/i} @$agents;
    return $context->{default_sample_rate};
  },
});
```

These requests no longer appear in Sentry's traces; errors in them are still reported.

More: [`traces_sampler`](https://metacpan.org/pod/Sentry::SDK#traces_sampler) · [Sample rates in Sentry](https://docs.sentry.io/concepts/key-terms/sample-rates/)

</details>

<details>
<summary><b>Drop a request once you know it is not worth tracing</b></summary>

Sometimes only the application knows that a request is uninteresting, e.g. once the run mode is known. `ignore_current_request` drops the request's root span and its spans, also those already ended:

<!-- recipe: drop-request-late -->
```perl
sub cgiapp_prerun ($self, $run_mode) {
  Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
}
```

Sentry shows no trace for these requests. Spans sent before the decision cannot be recalled: the buffer is sent after `batch_flush_interval` (5 seconds by default), 1000 spans or 5 MB.

More: [`ignore_current_request`](https://metacpan.org/pod/Sentry::SDK#ignore_current_request)

</details>

<details>
<summary><b>Keep expected errors out of the issues</b></summary>

A "not found" or a failed validation is part of the business, not a bug; as issues, they bury the real ones. `ignore_errors` drops exceptions of these classes and their subclasses, and a log keeps them countable:

<!-- recipe: expected-errors -->
```perl
use Scalar::Util qw(blessed);

Sentry::SDK->init({
  ignore_errors => ['MyApp::Error::Expected', qr/^Client closed connection/],
});

# Where the application turns them into a 404 or 422 response
Sentry::SDK->logger->info('Rejected: %s', [$error->message])
  if blessed $error && $error->isa('MyApp::Error::Expected');
```

The issues list only shows what needs fixing. The expected errors are in Sentry's logs, searchable and linked to their request's trace.

More: [`ignore_errors`](https://metacpan.org/pod/Sentry::SDK#ignore_errors) · [Filtering](https://metacpan.org/pod/Sentry::SDK::Manual#FILTERING)

</details>

<details>
<summary><b>Report failed calls to the APIs you depend on</b></summary>

A payment provider answering 503 rarely raises an exception in your code: the client returns the response, and the error is lost in a retry or a vague message. `capture_failed_requests` turns such responses into errors, with the request and the response, as the [HTTP client spec](https://develop.sentry.dev/sdk/foundations/client/integrations/http-client/#http-client-errors) describes:

<!-- recipe: failed-requests -->
```perl
Sentry::SDK->init({
  capture_failed_requests     => 1,
  failed_request_targets      => ['api.payments.example'],
  failed_request_status_codes => [[500, 599], 429],
});
```

Each such response becomes an `HTTPClientError` event with method, URL and headers of the request and status, headers and size of the response; credentials and tokens are filtered as everywhere. A 404 of a customer that does not exist stays the application's business, and calls to other hosts are left alone.

More: [`capture_failed_requests`](https://metacpan.org/pod/Sentry::SDK#capture_failed_requests)

</details>

<details>
<summary><b>Group errors your way</b></summary>

By default, Sentry groups errors by their stack trace. A timeout of a remote service then becomes a new issue for every place that calls it, while one generic database error class mixes unrelated failures. A fingerprint tells Sentry what belongs together:

<!-- recipe: grouping -->
```perl
use Scalar::Util qw(blessed);

Sentry::SDK->init({
  before_send => sub ($event, $hint) {
    my $error = $hint->{original_exception};
    return $event if !blessed $error;

    # Every timeout of a service is one issue, wherever it was called
    $event->{fingerprint} = ['timeout', $error->service]
      if $error->isa('MyApp::Error::Timeout');

    # Database errors: one issue per statement (with placeholders, not
    # values) and place
    $event->{fingerprint} = ['{{ default }}', $error->statement]
      if $error->isa('MyApp::Error::Database');
    return $event;
  },
});
```

Sentry shows one issue per service for the timeouts, with all the places they occurred in its events, and splits the database errors by statement.

More: [`before_send`](https://metacpan.org/pod/Sentry::SDK#before_send) · [Issue grouping in Sentry](https://docs.sentry.io/concepts/data-management/event-grouping/)

</details>

<details>
<summary><b>Mask your own personal data</b></summary>

The SDK filters credentials and, unless `send_default_pii` is on, the personal data it knows about. Names that only your application uses go into `pii_denylist`, which filters parameters, data keys and local variables of that name; `before_send` masks values in error messages:

<!-- recipe: mask-personal-data -->
```perl
Sentry::SDK->init({
  pii_denylist => ['customer_no'],
  before_send  => sub ($event, $hint) {
    for my $exception (($event->{exception}{values} // [])->@*) {
      $exception->{value} =~ s/\bC-\d{6,}\b/C-[Filtered]/g
        if defined $exception->{value};
    }
    return $event;
  },
});
```

The request's `customer_no` parameter and the customer numbers in error messages arrive as `[Filtered]`. What your application sets itself, e.g. with `set_user`, is sent as it is set.

More: [Privacy](https://metacpan.org/pod/Sentry::SDK::Manual#PRIVACY) · [Data scrubbing in Sentry](https://docs.sentry.io/security-legal-pii/scrubbing/)

</details>

<details>
<summary><b>Show an error id on the error page and collect feedback</b></summary>

A user who reports a problem should be able to point to the error. The error page shows the id of the error just reported, and a form sends the user's description as feedback linked to it. In Mojolicious, `templates/exception.production.html.ep`:

<!-- recipe: error-feedback/template -->
```html
<p>Something went wrong.</p>
% if (my $id = Sentry::SDK->last_event_id) {
<p>Error id: <%= $id %></p>
<form method="post" action="/feedback">
  %= csrf_field
  <input type="hidden" name="event_id" value="<%= $id %>">
  <textarea name="message"></textarea>
  <button>Send</button>
</form>
% }
```

And the route the form posts to:

<!-- recipe: error-feedback -->
```perl
$app->routes->post('/feedback' => sub ($c) {
  my $v = $c->validation;
  return $c->render(text => 'Please try again', status => 403)
    if $v->csrf_protect->has_error('csrf_token');
  Sentry::SDK->capture_feedback({
    message             => $c->param('message'),
    associated_event_id => $c->param('event_id'),
  });
  $c->render(text => 'Thank you!');
});
```

Support can search for the id in Sentry. The feedback appears under User Feedback and with the error's issue.

More: [`capture_feedback`](https://metacpan.org/pod/Sentry::SDK#capture_feedback) · [User Feedback in Sentry](https://docs.sentry.io/product/user-feedback/)

</details>

<details>
<summary><b>Trace important routes more often than the rest</b></summary>

With one rate for everything, a rare but important request, such as the checkout, is seldom traced. `traces_sampler` can give it its own rate, while a request that continues a trace keeps the decision of its caller, so that traces stay complete:

<!-- recipe: sample-by-route -->
```perl
Sentry::SDK->init({
  traces_sampler => sub ($context) {
    return $context->{default_sample_rate}
      if defined $context->{parent_sampled};
    my $url = $context->{'url.full'} // '';
    return 1    if $url =~ m{/checkout\b};
    return 0.01 if $url =~ m{/search\b};
    return 0.1;
  },
});
```

Every checkout shows up in Sentry's traces, the frequent searches only now and then.

More: [Sampling](https://metacpan.org/pod/Sentry::SDK::Manual#Sampling) · [Sample rates in Sentry](https://docs.sentry.io/concepts/key-terms/sample-rates/)

</details>

<details>
<summary><b>Measure an expensive piece of code</b></summary>

The integrations trace databases, HTTP and templates, but not your own work, such as rendering a PDF. A span around it, with attributes that explain its cost, shows which cases are slow:

<!-- recipe: custom-span -->
```perl
my $span = Sentry::SDK->start_span({
  name       => 'render invoice PDF',
  attributes => { 'sentry.op' => 'function', 'invoice.pages' => $invoice->pages },
});
my $pdf;
my $ok    = eval { $pdf = render_pdf($invoice); 1 };
my $error = $@;
$span->set_status('error') if !$ok;
$span->end;
die $error if !$ok;
```

The span appears in the request's trace with its duration. In Sentry's trace explorer, you can compare the durations by `invoice.pages`.

More: [Spans of your own](https://metacpan.org/pod/Sentry::SDK::Manual#Spans-of-your-own) · [Traces and spans in Sentry](https://docs.sentry.io/product/trace-explorer/)

</details>

<details>
<summary><b>Count business events</b></summary>

Orders placed or a cache's hit rate tell how the application is doing, beyond errors. Metrics record them, linked to the trace of the request that recorded them:

<!-- recipe: business-metrics -->
```perl
Sentry::SDK->metrics->count('order.placed', 1,
  { attributes => { payment => $order->payment } });
Sentry::SDK->metrics->distribution('order.total', $order->total);
Sentry::SDK->metrics->gauge('cache.hit_ratio', $hits / ($hits + $misses),
  { unit => 'ratio' });
```

Sentry charts the metrics over time, can split them by attribute, and leads from a value to the traces behind it.

More: [Metrics](https://metacpan.org/pod/Sentry::SDK::Manual#METRICS) · [Application metrics in Sentry](https://docs.sentry.io/product/metrics/)

</details>

<details>
<summary><b>Send Log4perl warnings as Sentry logs</b></summary>

The warnings an application logs tell what went wrong before an error, but they are scattered over servers. With `enable_logs`, the [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl) integration sends them as Sentry logs; configured with an instance, it sends only warnings and worse:

<!-- recipe: log4perl-logs -->
```perl
use Sentry::Integration::Log4perl;

Sentry::SDK->init({
  enable_logs  => 1,
  integrations => [Sentry::Integration::Log4perl->new(logs_level => 'warning')],
});
```

Sentry's logs show each warning with its logger, linked to the trace of the request that logged it. Messages below `warning` still become breadcrumbs of errors.

More: [Logs](https://metacpan.org/pod/Sentry::SDK::Manual#LOGS) · [Logs in Sentry](https://docs.sentry.io/product/logs/)

</details>

<details>
<summary><b>Monitor a cron job</b></summary>

A cron job that stops running fails silently. `monitor` checks in when the job starts and ends; with a schedule, Sentry creates the monitor and knows when a run is overdue. A metric and a log tell what each run did:

<!-- recipe: cron-job -->
```perl
Sentry::SDK->monitor('nightly-import', sub {
  my $count = import_records();
  Sentry::SDK->metrics->count('import.records', $count);
  Sentry::SDK->logger->info('Imported %s records', [$count]);
}, { schedule => { type => 'crontab', value => '0 3 * * *' }, checkin_margin => 30 });
```

Sentry's Crons page shows every run with its duration and alerts when a run fails or does not start in time. The metric and the log belong to the run's trace.

More: [`monitor`](https://metacpan.org/pod/Sentry::SDK#monitor) · [Cron monitoring in Sentry](https://docs.sentry.io/product/monitors-and-alerts/monitors/crons/)

</details>

<details>
<summary><b>Follow a trace through a job queue</b></summary>

A job that a request enqueues should appear in the request's trace, so that a slow or failing job can be traced to its cause. The request passes the trace along with the job, the worker continues it.

When enqueueing:

<!-- recipe: job-queue/enqueue -->
```perl
$queue->push({
  %job,
  sentry_trace => Sentry::SDK->get_traceparent,
  baggage      => Sentry::SDK->get_baggage,
});
```

In the worker:

<!-- recipe: job-queue/worker -->
```perl
Sentry::SDK->continue_trace(
  { 'sentry-trace' => $job->{sentry_trace}, baggage => $job->{baggage} },
  sub ($scope) {
    my $span = Sentry::SDK->start_span({
      name       => "job $job->{type}",
      attributes => { 'sentry.op' => 'queue.process' },
    });
    eval { run_job($job); 1 } or do {
      $span->set_status('error');
      Sentry::SDK->capture_exception($@);
    };
    $span->end;
  }
);
```

Sentry shows the job in the trace of the request that enqueued it, and its errors link to that trace.

More: [Distributed tracing](https://metacpan.org/pod/Sentry::SDK::Manual#Distributed-tracing) · [Distributed tracing in Sentry](https://docs.sentry.io/concepts/key-terms/tracing/distributed-tracing/)

</details>

<details>
<summary><b>Keep the jobs of a long-running worker apart</b></summary>

In a daemon, everything set on the scopes stays for the next job: the user of one job would appear on the errors of the next. `new_trace` runs each job with scopes and a trace of its own:

<!-- recipe: worker-isolation -->
```perl
while (my $job = $queue->next) {
  Sentry::SDK->new_trace(sub ($scope) {
    Sentry::SDK->set_user({ id => $job->{user_id} });
    my $span = Sentry::SDK->start_span({
      name       => "job $job->{type}",
      attributes => { 'sentry.op' => 'queue.process' },
    });
    eval { run_job($job); 1 } or do {
      $span->set_status('error');
      Sentry::SDK->capture_exception($@);
    };
    $span->end;
  });
}
```

Each job is a trace of its own in Sentry, and each error carries only the user of its job.

More: [`new_trace`](https://metacpan.org/pod/Sentry::SDK#new_trace) · [Scopes](https://metacpan.org/pod/Sentry::SDK::Manual#SCOPES)

</details>

<details>
<summary><b>See which feature flags were on</b></summary>

An error that only occurs with a new feature is found faster if the error tells which flags were evaluated. Record each evaluation where the application makes it:

<!-- recipe: feature-flags -->
```perl
my $enabled = $flags->is_enabled('new-checkout');
Sentry::SDK->add_feature_flag('new-checkout' => $enabled);
```

Errors of the request show the flags in their Feature Flags section, and Sentry can tell which flags the errors of an issue have in common. The result must be a boolean: a comparison, a JSON boolean, `1` or `0`. Other values such as `'off'` are ignored with a warning, as the spec demands.

More: [Feature flags](https://metacpan.org/pod/Sentry::SDK::Manual#FEATURE-FLAGS) · [Feature flags in Sentry](https://docs.sentry.io/product/issues/issue-details/feature-flags/)

</details>

## Follows Sentry's SDK specification

Sentry::SDK implements the [SDK specification](https://develop.sentry.dev/sdk/) Sentry publishes for its SDKs: scopes, the event pipeline, span streaming, trace propagation, sessions, client reports, logs, metrics and check-ins.

For each specification, [`sentry-spec-compliance.json`](../sentry-spec-compliance.json) declares the version and the sections that are fully implemented, following Sentry's [standard for spec compliance](https://develop.sentry.dev/sdk/getting-started/standards/spec-compliance/) (a draft for now). A section it does not list is not claimed, which does not mean it is missing.

Where Sentry::SDK deliberately deviates:

- **A request dropped late takes its buffered spans along.** In the spec, a span that has ended is never dropped, so a request found unwanted after it started would still send the spans that ended before. `ignore_current_request` drops them, too, so that a health check leaves no spans without their request. Spans sent already cannot be recalled.
- **Integrations need no opt-in.** The spec asks for opt-in where an integration creates much data. Here an integration switches on only when your application loads the module it instruments; sampling limits the volume, `disabled_integrations` turns an integration off.
- **Credentials are scrubbed by content, too.** The spec leaves content rules, and parsing payloads only to scrub them, to Sentry's server-side scrubbing. Sentry::SDK also filters bearer and basic credentials, private keys and the credentials in URLs and DBI data sources (such as DSNs) in the text it collects, masks tokens in the paths of outgoing requests (unless `send_default_pii`), and parses JSON request bodies to filter their keys. Raw text bodies, which the spec would send unchanged for server-side scrubbing, are not sent at all. Credentials then don't leave the host, whatever the scrubbing settings of the Sentry project.

## Privacy by default

- **Never sent:** the process environment (apart from `SERVER_NAME` and `SERVER_PORT`), raw request bodies, SQL bind values (unless `record_sql_params`), files other than Perl code and templates as source context.
- **Always filtered in what the SDK collects:** authorization headers and every header, cookie, query or form parameter and data key whose name looks like a password, secret, token, key, session or signature, in request data, breadcrumbs, span attributes and what the logging integrations log; bearer and basic credentials, private keys and passwords in URLs and DBI data sources, e.g. in local variables.
- **Sent as you set it:** what your application sets itself (`set_user`, `set_extra`, its own breadcrumbs, span attributes, messages and logs) goes out unchanged, as the [Sentry spec](https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-scrubbing) requires. Leave out what Sentry should not get, or remove it in `before_send`, `before_send_span` or `before_send_log`.
- **Only with `send_default_pii`:** cookies, client IP addresses, the user headers of authenticating proxies, unmasked ids in cache keys, paths and S3 keys, tokens in the paths of outgoing requests, values in MongoDB commands and LDAP filters, mail addresses of SMTP.
- **Sent unless you turn it off:** the values of local variables in stack traces of exceptions (with [`PadWalker`](https://metacpan.org/pod/PadWalker); those named like credentials are filtered), `include_local_variables => 0` sends none.
- **Your choice:** `denylist` adds names to filter in what the SDK collects, `pii_denylist` names to filter there unless `send_default_pii` is on, `max_request_body_size` limits form and JSON bodies, `include_source_context => 0` sends no source code.

To see exactly what would be sent, capture it with [`Sentry::Test`](https://metacpan.org/pod/Sentry::Test) in a test. The filtered names are listed in [`Sentry::DataScrubber`](https://metacpan.org/pod/Sentry::DataScrubber).

## Configuration

The most used options; all of them are in the [reference](https://metacpan.org/pod/Sentry::SDK#init).

| Option | Default | |
|---|---|---|
| `dsn` | `SENTRY_DSN` | where to send events; without one the SDK is off |
| `release` | `SENTRY_RELEASE` | version of your application |
| `environment` | `SENTRY_ENVIRONMENT`, else `production` | |
| `traces_sample_rate` | `SENTRY_TRACES_SAMPLE_RATE`, else off | share of root spans (requests, jobs) to send, 0 to 1 |
| `traces_sampler` | | decides per root span, also by the request's URL, method and headers |
| `sample_rate` | 1 | share of errors to send |
| `send_default_pii` | `SENTRY_SEND_DEFAULT_PII`, else off | cookies, client IPs |
| `before_send` | | change or drop events |
| `before_send_span` | | change spans |
| `ignore_errors`, `ignore_spans` | | drop errors by class or message, spans by name or attributes |
| `trace_propagation_targets` | all URLs | where outgoing requests carry the trace headers |
| `capture_failed_requests` | off | responses with a status of `failed_request_status_codes` (500–599) become errors |
| `in_app_include` | | modules that are your application's code |
| `enable_logs` | off | send what the application logs as Sentry logs |
| `debug` | `SENTRY_DEBUG` | diagnostic output on STDERR |

## Testing your application

```perl
use Sentry::Test;

my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });

# ... exercise the application, e.g. with Test::Mojo:
# GET /fails, whose action dies with "Something failed\n" ...

is $sentry->last_event->{exception}{values}[-1]{value}, 'Something failed';
is $sentry->last_root_span->{name}, 'GET /fails';
```

It captures however the application initializes the SDK (plugin, middleware, `init`), also without DSN; nothing leaves the process. See [testing in the manual](https://metacpan.org/pod/Sentry::SDK::Manual#TESTING).

## Dependencies and supply chain

Every dependency runs with your application's permissions, so Sentry::SDK keeps the list short:

| | |
|---|---|
| **Required at runtime** | Perl core modules, plus [`IO::Socket::SSL`](https://metacpan.org/pod/IO::Socket::SSL) and [`Net::SSLeay`](https://metacpan.org/pod/Net::SSLeay) for https DSNs, [`PadWalker`](https://metacpan.org/pod/PadWalker) for local variables |
| **Optional** | [`Mojolicious`](https://metacpan.org/pod/Mojolicious), used only if your application loads it; [`Cpanel::JSON::XS`](https://metacpan.org/pod/Cpanel::JSON::XS) for faster JSON; [`Plack`](https://metacpan.org/pod/Plack) for the PSGI middleware, [`CGI::Application`](https://metacpan.org/pod/CGI::Application) and [`CGI`](https://metacpan.org/pod/CGI) for its plugin |

Integrations never install the library they instrument. They switch on when your application loads it.

Releases are normally made by CI from `master` after manual approval: it uploads to CPAN and tags the release commit. The CI actions are pinned by commit SHA.

CPAN installs the newest release of everything by default. To deploy exactly what you tested, pin your versions, for example with a `cpanfile.snapshot` and [`Carton`](https://metacpan.org/pod/Carton).

## Compatibility

| | |
|---|---|
| Perl | 5.30 and newer, tested up to the latest release, on Linux and macOS |
| [`Mojolicious`](https://metacpan.org/pod/Mojolicious) | optional; 8.0 and newer |
| mod_perl | 2.0, prefork MPM |
| Sentry | sentry.io and self-hosted 26.8 or newer; older versions drop the spans |

## Upgrading from 1.x

2.0 is a major release: scopes replace the hub, request data is private by default, and the names of transactions and spans follow Sentry's conventions. The [migration guide](../MIGRATION.md) lists every incompatible change with before/after code.

## Contributing · Security · License

Bug reports and pull requests are welcome on [GitHub](https://github.com/heiseonline/perl-sentry-sdk/issues); [CONTRIBUTING](CONTRIBUTING.md) describes how releases are made. Please report security issues privately to the author (see [MetaCPAN](https://metacpan.org/pod/Sentry::SDK#AUTHOR)) instead of in a public issue.

Sentry::SDK is free software under the same terms as Perl itself, see [LICENSE](../LICENSE).
