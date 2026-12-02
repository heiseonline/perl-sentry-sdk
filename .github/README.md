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

- **Errors with context.** Chained exceptions, stack traces with source context, breadcrumbs from SQL, HTTP and logs, and the request that failed.
- **Tracing that connects.** Transactions and spans for requests, database queries, HTTP calls and templates, continued across services via `sentry-trace` and `baggage`.
- **Correct under concurrency.** Every request gets its own scope, also across [`Mojo::Promise`](https://metacpan.org/pod/Mojo::Promise), timers and non-blocking HTTP callbacks.
- **Private by default.** Credentials, cookies and personal data are scrubbed before anything leaves the process.
- **Never in the way.** Events are sent after the response, non-blocking where an event loop runs, and an integration that doesn't fit your versions switches itself off instead of breaking your app.
- **Small footprint.** The core depends on Perl core modules only. [`Mojolicious`](https://metacpan.org/pod/Mojolicious) is optional.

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
# TODO: final API of the PSGI middleware
enable 'SentrySDK', dsn => $ENV{SENTRY_DSN};
```

</details>

<details>
<summary><b>Scripts and workers</b></summary>

```perl
use Sentry::SDK;

Sentry::SDK->init({ dsn => $ENV{SENTRY_DSN} });

eval { run_import(); 1 } or Sentry::SDK->capture_exception($@);
```

<!-- TODO: zero-config variant (Sentry::SDK::Auto via PERL5OPT) and cron check-ins -->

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
| **Errors** | exceptions incl. [`Exception::Class`](https://metacpan.org/pod/Exception::Class) / [`Throwable`](https://metacpan.org/pod/Throwable) / [`Mojo::Exception`](https://metacpan.org/pod/Mojo::Exception), chained causes, mechanism, source context, local variables *(opt-in)* |
| **Tracing** | request transactions, spans for DB / HTTP / templates / subprocesses, distributed tracing, sampling and `traces_sampler` |
| **Context** | request data, user, tags, contexts, breadcrumbs, release and environment from CI or git |
| **Products** | release health, structured logs, metrics, cron check-ins, user feedback, attachments |
| **Control** | `before_send`, `ignore_errors`, `sample_rate`, rate limits, client reports |

<!-- TODO: verify every row against the final feature set -->

## Integrations

| Area | Supported |
|---|---|
| Web | [`Mojolicious`](https://metacpan.org/pod/Mojolicious), [`CGI::Application`](https://metacpan.org/pod/CGI::Application), [`Plack`](https://metacpan.org/pod/Plack) / PSGI, [`FCGI`](https://metacpan.org/pod/FCGI) (FastCGI) |
| Databases | [`DBI`](https://metacpan.org/pod/DBI), [`DBIx::Class`](https://metacpan.org/pod/DBIx::Class), [`MongoDB`](https://metacpan.org/pod/MongoDB), [`Redis`](https://metacpan.org/pod/Redis), [`Cache::Memcached`](https://metacpan.org/pod/Cache::Memcached), [`Search::Elasticsearch`](https://metacpan.org/pod/Search::Elasticsearch) |
| HTTP clients | [`LWP::UserAgent`](https://metacpan.org/pod/LWP::UserAgent) (incl. [`LWP::Simple`](https://metacpan.org/pod/LWP::Simple), [`WWW::Mechanize`](https://metacpan.org/pod/WWW::Mechanize)), [`HTTP::Tiny`](https://metacpan.org/pod/HTTP::Tiny), [`Mojo::UserAgent`](https://metacpan.org/pod/Mojo::UserAgent) |
| Templates | [`Mojo::Template`](https://metacpan.org/pod/Mojo::Template), [`Template`](https://metacpan.org/pod/Template) (Template Toolkit), [`HTML::Template`](https://metacpan.org/pod/HTML::Template), [`XML::LibXSLT`](https://metacpan.org/pod/XML::LibXSLT) |
| Logging | [`Log::Log4perl`](https://metacpan.org/pod/Log::Log4perl), [`Mojo::Log`](https://metacpan.org/pod/Mojo::Log) *(opt-in)* |
| Other | subprocesses ([`Mojo::IOLoop::Subprocess`](https://metacpan.org/pod/Mojo::IOLoop::Subprocess)), mail, [`SOAP::Lite`](https://metacpan.org/pod/SOAP::Lite), [`Net::LDAP`](https://metacpan.org/pod/Net::LDAP), [`Net::FTP`](https://metacpan.org/pod/Net::FTP) |

Integrations switch on automatically when the module is loaded.

<!-- TODO: final list, per-row status, link each to its POD -->

## How it works

```mermaid
flowchart TD
  app["your code"] --> scopes["scopes<br/>global · isolation · current"]
  scopes --> pipeline["before_send · sampling<br/>scrubbing"]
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
| **Optional** | [`Mojolicious`](https://metacpan.org/pod/Mojolicious), used only if your application loads it; [`Cpanel::JSON::XS`](https://metacpan.org/pod/Cpanel::JSON::XS) for faster JSON |

Integrations never install the library they instrument. They switch on when your application loads it.

Releases are built from the tagged commit and uploaded to CPAN by CI, after manual approval. The CI actions are pinned by commit SHA.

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
| Sentry | sentry.io and self-hosted |

## Upgrading from 1.x

2.0 is a major release. The [migration guide](../MIGRATION.md) lists every incompatible change with its migration step.

## Contributing · Security · License

<!-- TODO: CONTRIBUTING (dev setup, tests, lint), SECURITY.md (private reporting), license -->
