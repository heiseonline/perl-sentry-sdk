<div align="center">

# Sentry::SDK

**Error monitoring and tracing for Perl, done the way the official Sentry SDKs do it.**

[![CI](https://github.com/heiseonline/perl-sentry-sdk/actions/workflows/ci.yml/badge.svg)](https://github.com/heiseonline/perl-sentry-sdk/actions/workflows/ci.yml)
[![CPAN](https://img.shields.io/cpan/v/Sentry-SDK?label=CPAN)](https://metacpan.org/dist/Sentry-SDK)
[![Perl](https://img.shields.io/badge/perl-5.30%2B-39457E)](#compatibility)
[![License](https://img.shields.io/cpan/l/Sentry-SDK)](../LICENSE)

[Quick start](#quick-start) · [What you get](#what-you-get) · [Integrations](#integrations) · [Privacy](#privacy-by-default) · [Manual](https://metacpan.org/pod/Sentry::SDK::Manual) · [Upgrading from 1.x](../MIGRATION.md) · [API reference](https://metacpan.org/pod/Sentry::SDK)

<img src="images/error.png" width="820" alt="An unhandled exception in Sentry: the stack trace of a Perl module with source context and the local variables of the frame, a password among them filtered">

<sub>An unhandled exception from a Perl module: source context and the local variables of the frame, the password filtered.</sub>

</div>

---

## Why Sentry::SDK

- **Errors with context.** Chained exceptions, stack traces with source context, breadcrumbs from SQL, HTTP and logging, and the request that failed. Exceptions nobody catches are reported, too.
- **Tracing.** Spans for requests, database queries, caches, HTTP calls and templates, streamed in batches per trace as they end. Requests continue the trace of incoming `sentry-trace` and `baggage` headers, outgoing requests carry them on.
- **Correct under concurrency.** Every request gets its own scope, also across [`Mojo::Promise`](https://metacpan.org/pod/Mojo::Promise), timers and non-blocking HTTP callbacks.
- **Private by default.** Request data leaves out cookies, client IPs and the process environment unless you enable `send_default_pii` (or set `SENTRY_SEND_DEFAULT_PII=1`, e.g. for one application of a host). Credentials and session cookies are always filtered.
- **Never in the way.** Workers of PSGI and FastCGI servers hand their events to a sender process, Mojolicious sends in the background of its event loop, CGI::Application and mod_perl after the response, scripts with a 2-second limit. An integration that doesn't fit your versions switches itself off instead of breaking your app.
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
  <img src="images/trace.png" alt="The trace of one request in Sentry: database, Redis, cache and template spans, and HTTP calls to other services with their own spans">
  <br>
  <sub>One request across several services: database, Redis, cache and template spans, and the HTTP calls between them.</sub>
</p>

<details>
<summary>More: the breadcrumbs of the error above</summary>
<p align="center">
  <img src="images/breadcrumbs.png" width="700" alt="The breadcrumbs of the error in Sentry: SQL queries, an HTTP call with its status and log messages of the application, newest first">
</p>
</details>

| | |
|---|---|
| **Errors** | uncaught exceptions; strings, [`Exception::Class`](https://metacpan.org/pod/Exception::Class), [`Throwable`](https://metacpan.org/pod/Throwable), [`Mojo::Exception`](https://metacpan.org/pod/Mojo::Exception) and other objects with their stack traces; chained causes, mechanism, source context, local variables (with [`PadWalker`](https://metacpan.org/pod/PadWalker)); `ignore_errors`, `sample_rate`, `before_send` |
| **Tracing** | a root span per request or job; spans for databases, caches, HTTP, templates, subprocesses and `functions_to_trace`; your own spans with `start_span` ([`Sentry::Tracing::Span`](https://metacpan.org/pod/Sentry::Tracing::Span)); `traces_sample_rate`, `traces_sampler`, `ignore_spans`, `before_send_span` |
| **Distributed tracing** | incoming and outgoing `sentry-trace` and `baggage`, `continue_trace` for job queues, `SENTRY_TRACE` / `SENTRY_BAGGAGE` for child processes, `trace_propagation_targets` |
| **Release health** | sessions of requests and program runs, crash-free rates per release (with `release` set) |
| **Crons** | check-ins of cron jobs with `monitor` or `capture_check_in`, monitors created from the code |
| **Logs and metrics** | structured logs with `Sentry::SDK->logger` (and, with `enable_logs`, what [`Mojo::Log`](https://metacpan.org/pod/Mojo::Log) and [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl) log); counters, gauges and distributions with `Sentry::SDK->metrics`; linked to the trace, sent in batches |
| **User feedback and attachments** | `capture_feedback` linked to the error a user saw; files attached to the events of a scope |
| **Context** | request data, user, tags, contexts, breadcrumbs (also from [`Mojo::Log`](https://metacpan.org/pod/Mojo::Log) and [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl)), feature flags evaluated (`add_feature_flag`), release and environment |
| **Delivery** | sender process for persistent workers, rate limits, backoff, fewer traces while Sentry is slow or rate-limits (`enable_backpressure_handling`), client reports, gzip for large envelopes, proxies |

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

Integrations switch on automatically when your application loads the module; they never load or install it themselves. Each link leads to the integration's documentation; the [manual](https://metacpan.org/pod/Sentry::SDK::Manual#INTEGRATIONS) shows what each one records and masks. Turn one off with `disabled_integrations`, or configure it by passing an instance in `integrations`.

## How it works

```mermaid
flowchart TD
  app["your code and the integrations"] --> scopes["scopes<br/>global · isolation · current"]
  scopes --> pipeline["sampling · ignore rules · scrubbing<br/>before_send"]
  pipeline --> transport["transport<br/>sender process · event loop · after the response"]
  transport --> sentry[("Sentry")]
```

Data you set (user, tags, breadcrumbs) goes into **scopes**. The *global* scope holds what applies to the whole process, the *isolation* scope what belongs to one request or job (each web request gets its own, so nothing leaks into the next one), the *current* scope what belongs to one block of code, such as the active span. An event gets the data of all three.

Captured events then pass sampling, `ignore_errors`, the scrubbing of personal data and your `before_send` hooks (spans: `ignore_spans` when they start, `before_send_span` when they end), and go to the transport, which sends them without making the response wait: from a sender process, in the background of the event loop or after the response has gone out.

## Privacy by default

- **Never sent:** the process environment (apart from `SERVER_NAME` and `SERVER_PORT`), raw request bodies, SQL bind values (unless `record_sql_params`), files other than Perl code and templates as source context.
- **Always filtered:** authorization headers and every header, cookie, query or form parameter and data key whose name looks like a password, secret, token, key, session or signature, in what the integrations collect (request data, breadcrumbs, span attributes) and in the `extra` and `user` of events.
- **Sent as you set it:** breadcrumbs, span attributes, messages and a request your application sets itself, as the [Sentry spec](https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-scrubbing) requires. Filter them in `before_send` or `before_send_span` if needed.
- **Only with `send_default_pii`:** cookies, client IP addresses, the user headers of authenticating proxies, unmasked ids in cache keys, paths and S3 keys, values in MongoDB commands and LDAP filters, mail addresses of SMTP.
- **Sent unless you turn it off:** the values of local variables in stack traces of exceptions (with [`PadWalker`](https://metacpan.org/pod/PadWalker); those named like credentials are filtered), `include_local_variables => 0` sends none.
- **Your choice:** `denylist` adds names to filter, `pii_denylist` names to filter unless `send_default_pii` is on, `max_request_body_size` limits form and JSON bodies, `include_source_context => 0` sends no source code.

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
