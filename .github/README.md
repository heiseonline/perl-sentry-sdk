<!-- DRAFT: structure and tone for review. Final content is written before the 2.0.0 release. -->

<div align="center">

# Sentry::SDK

**Error monitoring and tracing for Perl, done the way the official Sentry SDKs do it.**

[![CI](https://github.com/heiseonline/perl-sentry-sdk/actions/workflows/ci.yml/badge.svg)](https://github.com/heiseonline/perl-sentry-sdk/actions/workflows/ci.yml)
[![CPAN](https://img.shields.io/cpan/v/Sentry-SDK?label=CPAN)](https://metacpan.org/dist/Sentry-SDK)
[![Perl](https://img.shields.io/badge/perl-5.30%2B-39457E)](#compatibility)
[![License](https://img.shields.io/cpan/l/Sentry-SDK)](../LICENSE)

[Quick start](#quick-start) · [What you get](#what-you-get) · [Integrations](#integrations) · [Privacy](#privacy-by-default) · [Upgrading from 1.x](../MIGRATION.md) · [API reference](https://metacpan.org/pod/Sentry::SDK)

<!-- TODO screenshot: an error in Sentry with stack trace, source context and breadcrumbs (light/dark via <picture>) -->

</div>

---

## Why Sentry::SDK

- **Errors with context.** Chained exceptions, stack traces with source context, breadcrumbs from SQL and HTTP, and the request that failed.
- **Tracing.** Transactions and spans for requests, database queries, caches, HTTP calls and templates. Requests continue the trace of incoming `sentry-trace` and `baggage` headers, outgoing requests carry them on.
- **Correct under concurrency.** Every request gets its own scope, also across [`Mojo::Promise`](https://metacpan.org/pod/Mojo::Promise), timers and non-blocking HTTP callbacks.
- **Private by default.** Request data leaves out cookies, client IPs and the process environment unless you enable `send_default_pii` (or set `SENTRY_SEND_DEFAULT_PII=1`, e.g. for one application of a host). Credentials and session cookies are always filtered.
- **Never in the way.** Mojolicious apps send in the background of the event loop, CGI::Application apps after the response, scripts with a 2-second limit. An integration that doesn't fit your versions switches itself off instead of breaking your app.
- **Small footprint.** The core needs Perl core modules plus [`IO::Socket::SSL`](https://metacpan.org/pod/IO::Socket::SSL) for https. [`Mojolicious`](https://metacpan.org/pod/Mojolicious) is optional.

## Quick start

```sh
cpanm Sentry::SDK
```

<details open>
<summary><b>Mojolicious</b></summary>

```perl
plugin SentrySDK => {
  dsn                => 'https://<key>@<org>.ingest.sentry.io/<project>',
  traces_sample_rate => 0.2,
};
```

</details>

<details>
<summary><b>CGI::Application</b></summary>

```perl
package My::App;
use parent 'CGI::Application';
use CGI::Application::Plugin::Sentry;
```

That's all: the DSN, release and environment come from `SENTRY_DSN`, `SENTRY_RELEASE` and `SENTRY_ENVIRONMENT`. For more options, initialize once at process start, before the request loop:

```perl
use Sentry::SDK;

Sentry::SDK->init({ traces_sample_rate => 0.2 });
```

</details>

<details>
<summary><b>Plack / PSGI</b></summary>

```perl
# app.psgi
use Plack::Builder;

builder {
  enable 'SentrySDK', dsn => $ENV{SENTRY_DSN}, traces_sample_rate => 0.2;
  $app;
};
```

Every request gets a transaction; events are sent after the server has written the response.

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

Sentry::SDK->init({ dsn => $ENV{SENTRY_DSN}, traces_sample_rate => 0.2 });
```

Every request of the server gets a transaction, whatever handles it: [`ModPerl::Registry`](https://metacpan.org/pod/ModPerl::Registry) and [`ModPerl::PerlRun`](https://metacpan.org/pod/ModPerl::PerlRun) scripts, your own handlers, and [`CGI::Application`](https://metacpan.org/pod/CGI::Application) applications without the plugin. Events are sent in the cleanup phase, after the response. The same `init` before the loop covers FastCGI ([`FCGI`](https://metacpan.org/pod/FCGI), [`CGI::Fast`](https://metacpan.org/pod/CGI::Fast)).

</details>

<details>
<summary><b>Scripts and workers</b></summary>

```perl
use Sentry::SDK;

Sentry::SDK->init({ dsn => $ENV{SENTRY_DSN} });

eval { run_import(); 1 } or Sentry::SDK->capture_exception($@);
```

Exceptions nobody catches are reported as well. Without changing the script, [`Sentry::SDK::Auto`](https://metacpan.org/pod/Sentry::SDK::Auto) initializes the SDK from the `SENTRY_*` environment variables:

```sh
SENTRY_DSN=... perl -MSentry::SDK::Auto import.pl
# or for every perl process: export PERL5OPT=-MSentry::SDK::Auto
```

<!-- TODO: cron check-ins -->

</details>

Then add context wherever it helps:

```perl
Sentry::SDK->set_user({ id => $user->id });
Sentry::SDK->set_tag(tenant => $tenant);
Sentry::SDK->add_breadcrumb({ category => 'cart', message => 'item added' });
```

## What you get

<!-- TODO screenshot: trace waterfall of one request (DB, HTTP, template spans) -->

| | |
|---|---|
| **Errors** | uncaught exceptions, exceptions incl. [`Exception::Class`](https://metacpan.org/pod/Exception::Class) / [`Throwable`](https://metacpan.org/pod/Throwable) / [`Mojo::Exception`](https://metacpan.org/pod/Mojo::Exception), chained causes, mechanism, source context |
| **Tracing** | request transactions, spans for DB / cache / HTTP / templates / subprocesses, incoming and outgoing `sentry-trace` and `baggage` (a process started with `SENTRY_TRACE` / `SENTRY_BAGGAGE` continues their trace), `traces_sample_rate`, your own transactions and spans ([`Sentry::Tracing::Transaction`](https://metacpan.org/pod/Sentry::Tracing::Transaction), [`Sentry::Tracing::Span`](https://metacpan.org/pod/Sentry::Tracing::Span)) |
| **Context** | request data, user, tags, contexts, breadcrumbs, release and environment (`SENTRY_RELEASE`, `SENTRY_ENVIRONMENT`) |
| **Control** | `before_send`, `ignore_errors`, `sample_rate`, rate limits, client reports |

*Planned for 2.0:* local variables in stack frames, `traces_sampler`, release from CI or git, release health, structured logs, metrics, cron check-ins, user feedback, attachments.

<!-- TODO: verify every row against the final feature set -->

## Integrations

| Area | Available | Planned |
|---|---|---|
| Web | [`Mojolicious`](https://metacpan.org/pod/Mojolicious), [`CGI::Application`](https://metacpan.org/pod/CGI::Application), [`Plack`](https://metacpan.org/pod/Plack) / PSGI, [`FCGI`](https://metacpan.org/pod/FCGI) / [`CGI::Fast`](https://metacpan.org/pod/CGI::Fast) (FastCGI), [`mod_perl2`](https://metacpan.org/pod/mod_perl2) | |
| Databases | [`DBI`](https://metacpan.org/pod/DBI), [`Redis`](https://metacpan.org/pod/Redis) / [`Redis::Fast`](https://metacpan.org/pod/Redis::Fast), [`Cache::Memcached`](https://metacpan.org/pod/Cache::Memcached) | [`DBIx::Class`](https://metacpan.org/pod/DBIx::Class), [`MongoDB`](https://metacpan.org/pod/MongoDB), [`Search::Elasticsearch`](https://metacpan.org/pod/Search::Elasticsearch) |
| HTTP clients | [`LWP::UserAgent`](https://metacpan.org/pod/LWP::UserAgent) (incl. [`LWP::Simple`](https://metacpan.org/pod/LWP::Simple), [`WWW::Mechanize`](https://metacpan.org/pod/WWW::Mechanize)), [`Mojo::UserAgent`](https://metacpan.org/pod/Mojo::UserAgent) | [`HTTP::Tiny`](https://metacpan.org/pod/HTTP::Tiny) |
| Templates | [`Mojo::Template`](https://metacpan.org/pod/Mojo::Template), [`Template`](https://metacpan.org/pod/Template) (Template Toolkit) | [`HTML::Template`](https://metacpan.org/pod/HTML::Template), [`HTML::Template::Pro`](https://metacpan.org/pod/HTML::Template::Pro), [`XML::LibXSLT`](https://metacpan.org/pod/XML::LibXSLT) |
| Logging | | [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl), [`Mojo::Log`](https://metacpan.org/pod/Mojo::Log) |
| Async | [`Mojo::IOLoop`](https://metacpan.org/pod/Mojo::IOLoop), [`Mojo::Promise`](https://metacpan.org/pod/Mojo::Promise), [`Mojo::IOLoop::Subprocess`](https://metacpan.org/pod/Mojo::IOLoop::Subprocess) | |
| Other | | subprocesses (`system`, backticks, [`IPC::Open3`](https://metacpan.org/pod/IPC::Open3), [`IPC::Cmd`](https://metacpan.org/pod/IPC::Cmd)), mail ([`MIME::Lite`](https://metacpan.org/pod/MIME::Lite)), socket connects, `sleep`, [`SOAP::Lite`](https://metacpan.org/pod/SOAP::Lite), [`Net::LDAP`](https://metacpan.org/pod/Net::LDAP), [`Net::FTP`](https://metacpan.org/pod/Net::FTP), [`Image::Magick`](https://metacpan.org/pod/Image::Magick) |

Integrations switch on automatically when the module is loaded.

<!-- TODO: final list, per-row status, link each to its POD -->

## How it works

```mermaid
flowchart TD
  app["your code"] --> scopes["scopes<br/>global · isolation · current"]
  scopes --> pipeline["sampling · ignore rules<br/>before_send"]
  pipeline --> transport["transport<br/>after the response"]
  transport --> sentry[("Sentry")]
```

<!-- TODO: short explanation of scopes; keep it to one screen -->

## Privacy by default

<!-- TODO: what is never sent, what send_default_pii adds, denylist, max_request_body_size, how to verify with before_send -->

## Dependencies and supply chain

Every dependency runs with your application's permissions, so Sentry::SDK keeps the list short:

| | |
|---|---|
| **Required** | Perl core modules, plus [`IO::Socket::SSL`](https://metacpan.org/pod/IO::Socket::SSL) and [`Net::SSLeay`](https://metacpan.org/pod/Net::SSLeay) for https DSNs |
| **Optional** | [`Mojolicious`](https://metacpan.org/pod/Mojolicious), used only if your application loads it; [`Cpanel::JSON::XS`](https://metacpan.org/pod/Cpanel::JSON::XS) for faster JSON; [`Plack`](https://metacpan.org/pod/Plack) for the PSGI middleware, [`CGI::Application`](https://metacpan.org/pod/CGI::Application) and [`CGI`](https://metacpan.org/pod/CGI) for its plugin |

Integrations never install the library they instrument. They switch on when your application loads it.

Releases are normally made by CI from `master` after manual approval: it uploads to CPAN and tags the release commit. The CI actions are pinned by commit SHA.

CPAN installs the newest release of everything by default. To deploy exactly what you tested, pin your versions, for example with a `cpanfile.snapshot` and [`Carton`](https://metacpan.org/pod/Carton).

## Configuration

<!-- TODO: table of the 10 most used options with defaults; link to the full list in the POD -->

## Testing your application

<!-- TODO: Sentry::Test / memory transport recipe: assert on captured events without a DSN -->

## Compatibility

| | |
|---|---|
| Perl | 5.30 and newer, tested up to the latest release |
| [`Mojolicious`](https://metacpan.org/pod/Mojolicious) | optional; 8.0 and newer |
| Sentry | sentry.io and self-hosted 20.6.0 or newer (envelope endpoint) |

## Upgrading from 1.x

2.0 is a major release. Until it is published, the `{{$NEXT}}` section of [Changes](../Changes) lists every incompatible change with its migration step; the [migration guide](../MIGRATION.md) is being written.

## Contributing · Security · License

<!-- TODO: CONTRIBUTING (dev setup, tests, lint), SECURITY.md (private reporting), license -->
