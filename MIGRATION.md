# Upgrading from Sentry::SDK 1.x to 2.x

This guide lists what an application on 1.x has to change for 2.x, and the
changes in behavior that otherwise make data go missing or look different
in Sentry. New features are described in
[`Sentry::SDK`](https://metacpan.org/pod/Sentry::SDK) and
[`Sentry::SDK::Manual`](https://metacpan.org/pod/Sentry::SDK::Manual), all
changes in [Changes](Changes). Coming from 2.0.0, read
[From 2.0.0](#from-200) as well.

## Checklist

1. Filters in `before_send` no longer drop traces: move them to
   `traces_sampler` or `ignore_spans` ([more](#dropping-requests-from-tracing)).
2. Perl 5.30; declare modules 1.x pulled in, e.g. `Mojolicious` or
   `Try::Tiny` ([more](#dependencies)).
3. Replace `Sentry::Hub` calls with `Sentry::SDK` ([more](#hub-and-scopes)).
4. Tracing sends spans: Sentry 26.8 or newer, also self-hosted;
   `start_transaction` is `start_span` ([more](#tracing)).
5. `%ENV` is no longer sent, cookies and client IPs only with
   `send_default_pii`; names of personal data go into `pii_denylist`
   ([more](#personal-data)).
6. Adapt searches, alerts and `before_send` to new request and span names
   and header names ([more](#names-in-sentry)).
7. Issues regroup once ([more](#issue-grouping)).
8. Register `Mojolicious::Plugin::SentrySDK` first; set CGI::Application
   request data in `cgiapp_prerun` ([more](#framework-plugins)).
9. Tests use `Sentry::Test` ([more](#tests)).
10. Allow `/api/<project>/envelope/`; `ca_certs` replaces `MOJO_CA_FILE`;
    `flush` before `POSIX::_exit` or `exec` ([more](#sending)).
11. `init` dies on invalid option values, also of `SENTRY_*` variables;
    `DEBUG` is no longer read, use `SENTRY_DEBUG`
    ([more](#options-and-debugging)).
12. Sessions, local variables, more spans and failed HTTP requests (5xx)
    are sent by default ([more](#new-data-by-default)).
13. `Sentry::Severity->Warning` is `Sentry::Severity::WARNING`; feature
    flags take booleans only ([more](#hooks-and-capturing)).

## Dependencies

- Perl 5.30 (was 5.24.1).
- No longer installed with the SDK:
  [`Mojolicious`](https://metacpan.org/pod/Mojolicious) (only recommended,
  for the Mojolicious plugin and integrations),
  [`Try::Tiny`](https://metacpan.org/pod/Try::Tiny),
  [`HTTP::Status`](https://metacpan.org/pod/HTTP::Status),
  [`Clone`](https://metacpan.org/pod/Clone),
  [`Readonly`](https://metacpan.org/pod/Readonly) and
  [`UUID::Tiny`](https://metacpan.org/pod/UUID::Tiny). Applications that
  use them declare them.
- New requirements, relevant where Perl modules come as system packages:
  [`PadWalker`](https://metacpan.org/pod/PadWalker) (XS),
  [`HTTP::Tiny`](https://metacpan.org/pod/HTTP::Tiny) 0.076, and
  [`IO::Socket::SSL`](https://metacpan.org/pod/IO::Socket::SSL) and
  [`Net::SSLeay`](https://metacpan.org/pod/Net::SSLeay) for https DSNs.

## Hub and scopes

Data lives in three scopes: global (the process), isolation (one per
request or job) and current (one per `with_scope` block). The framework
plugins give every request its own isolation scope. `configure_scope`,
`add_breadcrumb`, `set_tag`, `set_user` etc. write to the isolation scope.

| 1.x | 2.x |
|---|---|
| `$hub->configure_scope`, `add_breadcrumb`, `capture_*` | `Sentry::SDK->...` |
| `$hub->capture_exception($e, $hint)` | `Sentry::SDK->get_current_scope->capture_exception($e, $hint)` |
| `$hub->client` | `Sentry::SDK->get_client`, never undef; test `->is_active` |
| `$hub->bind_client($client)` | `Sentry::SDK->get_global_scope->set_client($client)` |
| `$hub->get_scope` | `Sentry::SDK->get_isolation_scope` for data of the request; `get_current_scope` inside `with_scope` |
| `$hub->push_scope` / `pop_scope` | `Sentry::SDK->with_scope($cb)`; `with_isolation_scope($cb)` around a job |
| `Sentry::Hub::Scope` | [`Sentry::Scope`](https://metacpan.org/pod/Sentry::Scope) |
| `$hub->start_transaction`, `$scope->get_span->start_child` | `Sentry::SDK->start_span` |
| `$scope->set_span($transaction)` | not needed: `start_span` makes its span the active one |
| `$hub->run`, `reset`, `scopes`, `sample` | gone |

```perl
# 1.x
my $hub = Sentry::Hub->get_current_hub;
$hub->push_scope;
Sentry::SDK->configure_scope(sub ($scope) { $scope->set_tag(job => $id) });
eval { run_job(); 1 } or Sentry::SDK->capture_exception($@);
$hub->pop_scope;

# 2.x
Sentry::SDK->with_isolation_scope(sub ($scope) {
  Sentry::SDK->set_tag(job => $id);
  eval { run_job(); 1 } or Sentry::SDK->capture_exception($@);
});
```

Inside `with_scope`, `configure_scope` and `set_tag` still write to the
isolation scope; to keep data in the block, change the scope the callback
gets. `with_scope` rethrows exceptions of the callback. `configure_scope`
does not call its callback while there is no active client (no DSN).

## Tracing

A request or job is a root span; spans are sent as they end
([spans](https://develop.sentry.dev/sdk/telemetry/spans/)). Sentry 26.8 or
newer is required, also self-hosted. The framework plugins start the root
span of each request themselves.

- `start_span` replaces `start_transaction` and `start_child`: it starts a
  child of the active span, or a root span if there is none, and makes it
  active until `end` (was `finish`).
- `description` becomes `name`, `op` the attribute `sentry.op`, `data` and
  `$span->set_tag` become attributes (`set_attribute`).
- `Sentry::Tracing::Transaction` and `Sentry::Tracing::Status` are gone.
- `start_span` never returns `undef`; unsampled, it returns a span that
  records nothing.
- The status of a span is `ok` or `error`; the HTTP status is in the
  attribute `http.response.status_code`.
- Requests of method `OPTIONS` (CORS preflights) are not traced unless
  `trace_options_requests` is set; their errors are reported.
- Event processors no longer get transactions (they get errors, messages
  and feedback). A processor that changed transactions becomes a `before_send_span` hook, or the method
  `process_span` of an integration
  ([spec](https://develop.sentry.dev/sdk/telemetry/spans/#replacing-event-processors)).
- An active span forks the current scope: what is set on the current scope
  while it runs ends with the span. Set data of the whole request on the
  isolation scope (`Sentry::SDK->set_tag` etc.).

```perl
# 1.x
my $transaction = Sentry::SDK->start_transaction({ name => 'import', op => 'task' });
my $span = $transaction->start_child({ op => 'db', description => 'load' });
$span->finish;
$transaction->finish;

# 2.x
my $root = Sentry::SDK->start_span({ name => 'import', attributes => { 'sentry.op' => 'task' } });
my $span = Sentry::SDK->start_span({ name => 'load', attributes => { 'sentry.op' => 'db' } });
$span->end;
$root->end;
```

### Dropping requests from tracing

`before_send` no longer gets traces. A filter that kept requests out of
Sentry stays in `before_send` for their errors; their spans are dropped by:

- `traces_sampler`, which decides per root span and gets the request:
  `url.full` (without query), `url.query`, `http.request.method` and
  `http.request.header.<name>` (lowercase name, list of values). It
  returns a number from 0 to 1; booleans and `undef` sample nothing, with
  a warning. `default_sample_rate` is the rate the SDK would take
  without a sampler: the decision of an incoming trace, which returning
  it inherits fully, else `traces_sample_rate`.
- `ignore_spans`, by span name (`GET /health`) or attributes; the root
  span of a request starts with `url.path`, `url.full`,
  `http.request.method`, `user_agent.original` and a few headers, scrubbed.
- `trace_ignore_status_codes`, by the HTTP status of the response, e.g.
  `[[301, 303], [305, 399], [401, 404]]`.
- `Sentry::SDK->ignore_current_request`, for decisions taken later in the
  request, e.g. by run mode.

```perl
# 1.x dropped errors and transactions here; 2.x only errors
before_send => sub ($event, $hint) {
  return undef if ($event->{request}{url} // '') =~ m{/health\z};
  return $event;
},
# 2.x: spans
traces_sample_rate => 0.2,
traces_sampler     => sub ($context) {
  return 0 if ($context->{'url.full'} // '') =~ m{/health\z};
  my $agents = $context->{'http.request.header.user-agent'} // [];
  return 0 if grep {/monitoring/} @$agents;
  # keep the caller's decision, so that traces across services stay whole
  return $context->{default_sample_rate};
},

# later in the request, e.g. in cgiapp_prerun
Sentry::SDK->ignore_current_request if $run_mode eq 'ping';
```

`before_send_span` changes the name and attributes of spans, but cannot
drop them.

### Outgoing requests

Outgoing HTTP requests carry `baggage` besides `sentry-trace` (as in 1.x),
with release, environment and the name of the root span, now from
`HTTP::Tiny` and other clients, too. `trace_propagation_targets` limits
them: a string matches URLs containing it, a regex is stricter.

```perl
Sentry::SDK->init({
  trace_propagation_targets => [qr{\Ahttps://api\.example\.com(?:[:/]|\z)}],
});
```

## Hooks and capturing

- `before_send` is called for errors and messages only. To drop errors
  by class, test `$hint->{original_exception}` rather than the type in the
  event (see [Issue grouping](#issue-grouping)):

  ```perl
  use Scalar::Util 'blessed';

  before_send => sub ($event, $hint) {
    my $error = $hint->{original_exception};
    return undef if blessed $error && $error->isa('My::Exception::NotFound');
    return $event;
  },
  ```

- `capture_message`, `capture_exception` and `capture_event` return
  `undef` when nothing was sent (no DSN, sampled out, dropped): check
  `defined` before showing or storing the id.
- The capture context (second argument) takes only `contexts`, `extra`,
  `fingerprint`, `level`, `tags` and `user`; other keys, e.g.
  `transaction_name`, are ignored. Set those on a scope in `with_scope`.
- The levels of [`Sentry::Severity`](https://metacpan.org/pod/Sentry::Severity)
  are constants: `Sentry::Severity->Warning` becomes
  `Sentry::Severity::WARNING`, or `WARNING` after
  `use Sentry::Severity qw(WARNING)`. The old class methods die when the
  line runs, so search the code for `Sentry::Severity->`; a misspelt
  constant stops compilation.
- `add_feature_flag` takes booleans only (a comparison, a JSON boolean,
  `1` or `0`). Others, e.g. `'off'` or `undef`, are ignored with a
  warning instead of counting by Perl's truth.

## Personal data

The process environment is no longer sent, only `SERVER_NAME` and
`SERVER_PORT`. Cookies, client IP headers and `REMOTE_ADDR` are sent only
with `send_default_pii`. Values of parameters, headers and cookies whose
names contain e.g. `auth`, `token`, `key`, `session` or `sid` are always
`[Filtered]`, also those of `keyword` or `author`.

Further names to filter go into `denylist` (always) or `pii_denylist`
(only without `send_default_pii`, for personal data; IP addresses are
built in).

```perl
Sentry::SDK->init({
  send_default_pii  => 1,                      # or SENTRY_SEND_DEFAULT_PII=1
  record_sql_params => 1,                      # DBI bind values, as in 1.x
  denylist          => ['customer_number'],
  pii_denylist      => ['email', 'birth_date'],
});

# Values of %ENV you need
Sentry::SDK->set_context(deployment => { pool => $ENV{POOL_NAME} });
```

Both only filter what the SDK collects (request data, breadcrumb and span
data, local variables). What the application sets itself (`set_user`,
`set_extra`, `set_context`, tags) is sent as set; filter it in
`before_send`.

Form and JSON bodies are sent up to `max_request_body_size`: `medium`
(default, 10 KB), `small`, `always` or `none`.

## Names in Sentry

| | 1.x | 2.x |
|---|---|---|
| Mojolicious request | `/users/:id` | `GET /users/:id` |
| [`CGI::Application`](https://metacpan.org/pod/CGI::Application) request | `GET show` | `GET My::App#show` |
| SQL span | op `sql.query`, named after the statement, data `args` | op `db`, named after the statement with its literals as `?`, `db.query.text`; bind values only with `record_sql_params` |
| [`LWP::UserAgent`](https://metacpan.org/pod/LWP::UserAgent) span | op `http` | op `http.client` |
| [`LWP::UserAgent`](https://metacpan.org/pod/LWP::UserAgent) breadcrumb | category `LWP::UserAgent`, data `url`, `method`, `status_code` | category `http`, data `url` (without query), `http.query`, `http.request.method`, `http.response.status_code`; level `warning` for 4xx, `error` for 5xx |
| Mojo template span | op `mojo.template` | op `template.render`, named `x.html.ep` |
| CGI::Application request header | `HTTP_USER_AGENT` | `User-Agent` |
| CGI::Application tags | `runtime`, `server_name` | gone: runtime context, `server_name` attribute |

The URL in request data has no query string; it is in `query_string`.

## Issue grouping

Sentry groups errors by exception type, value and frames, all of which
changed. Known errors open new issues once. Adapt fingerprint rules and
alerts that match them.

- String exceptions have the type `Error` (was
  [`Mojo::Exception`](https://metacpan.org/pod/Mojo::Exception)); values
  lose the trailing newline and appended stack traces.
- Frames have `filename` (was `file_name`), relative to `project_root`.
- The captured exception is the last of `exception.values`
  (`[-1]`, was `[0]`); causes come before it.
- `max_value_length` defaults to 8192 (was 250) and no longer cuts
  messages and exception values, which are sent whole.
- `project_root` (default: the working directory at `init`; Mojolicious:
  the application's home) decides which frames are application code.
  Daemons that change to `/` set it, e.g. `project_root => '/opt/my-app'`.
  `MOJO_HOME` is no longer read.

The die handler no longer turns string exceptions into `Mojo::Exception`
objects: code that calls `$@->message` on any exception checks `ref $@`.

## Framework plugins

### Mojolicious

[`Mojolicious::Plugin::SentrySDK`](https://metacpan.org/pod/Mojolicious::Plugin::SentrySDK)
initializes the SDK when it is registered, not when the server starts, so
commands and job workers report, too. Register it **before other
plugins**: hooks registered earlier run outside the request's scopes, and
a `reply.exception` helper defined later replaces the one that captures.

```perl
# 2.x: first plugin; commands that must not report get no DSN
plugin SentrySDK => { dsn => app->mode eq 'production' ? $dsn : '' };
```

### CGI::Application

[`CGI::Application::Plugin::Sentry`](https://metacpan.org/pod/CGI::Application::Plugin::Sentry)
initializes the SDK from `sentry_options` at the first request and again
only when they or the `SENTRY_*` variables change, not in every
`cgiapp_init`, and gives every request scopes of its own.

- Set request data, e.g. the user, in `cgiapp_prerun` or later; what is
  set in `cgiapp_init` belongs to no request.
- Exceptions that `error_mode` answers with a 3xx or 4xx status are no
  longer captured. Capture them yourself if you need them.
- The breadcrumbs `prerun` and `postrun` are gone.

## Sending

- Events go to the envelope endpoint `/api/<project>/envelope/`.
- Persistent workers (FastCGI, PSGI servers) send through a sender process
  of their own; `background_sender => 0` keeps sending in the worker.
- Certificates are always verified, also with `MOJO_INSECURE`.
  `MOJO_CA_FILE` is no longer read.
- Proxies set in the environment (`https_proxy`, `http_proxy`,
  `all_proxy`, `no_proxy`) are now used for Sentry, too.

```perl
# 1.x: MOJO_CA_FILE=/etc/ssl/my-ca.pem
# 2.x
Sentry::SDK->init({ ca_certs => '/etc/ssl/my-ca.pem' });

# A proxy of the environment that must not be used for Sentry
Sentry::SDK->init({ https_proxy => '' });

# Exits that skip END blocks (POSIX::_exit, exec)
Sentry::SDK->flush;
POSIX::_exit(0);
```

## Options and debugging

- Options are checked at `init`: an invalid value, also of a `SENTRY_*`
  variable such as `SENTRY_TRACES_SAMPLE_RATE`, makes it die with the
  option, the value and what it takes. Unknown options are dropped with a
  warning (with `debug`, `init` dies). `init` no longer changes the hash
  it gets.
- `CGI::Application::Plugin::Sentry` catches that in the request, logs it
  and serves the request without Sentry. Call `Sentry::SDK->init` at
  startup to have a misconfiguration stop the process.
- `init` also reads `SENTRY_DIST`, `SENTRY_SERVER_NAME`,
  `SENTRY_SAMPLE_RATE`, `SENTRY_SEND_DEFAULT_PII` and `SENTRY_ENABLE_LOGS`
  for options it is not given, and continues the trace of
  `SENTRY_TRACE` and `SENTRY_BAGGAGE`: check what the deployment sets.
- What `Log::Log4perl` or `Mojo::Log` log becomes Sentry logs only for
  the integrations named in `enable_logs`:
  `enable_logs => ['Log4perl']`, or `SENTRY_ENABLE_LOGS=Log4perl,MojoLog`
  in the deployment. `Sentry::SDK->logger` needs no option.
- An integration configured by passing an instance in `integrations` needs
  its class loaded first (`use Sentry::Integration::DBI;`): the SDK loads
  an integration only once the module it instruments is loaded.
- `get_options` returns a read-only object with a method per option.

  ```perl
  # 1.x
  my $rate = Sentry::Hub->get_current_hub->client->get_options->{traces_sample_rate};

  # 2.x
  my $rate = Sentry::SDK->get_client->get_options->traces_sample_rate;
  ```

- `DEBUG` is no longer read; use `SENTRY_DEBUG=1` or the option `debug`.
  Debug output goes to STDERR (was STDOUT).

## New data by default

- **Sessions** for release health whenever a `release` is set
  (`SENTRY_RELEASE`): one per request or per run of a script. A request
  that dies counts as `unhandled`; only a process dying counts as
  `crashed`.
- **Local variables** of stack frames. Names like credentials are
  filtered, others are sent as they are, also without `send_default_pii`.
- **Spans and breadcrumbs of more modules,** e.g.
  [`DBI`](https://metacpan.org/pod/DBI) connections, `HTTP::Tiny`,
  [`IPC::Open3`](https://metacpan.org/pod/IPC::Open3),
  [`DBIx::Class`](https://metacpan.org/pod/DBIx::Class),
  [`Net::SMTP`](https://metacpan.org/pod/Net::SMTP); see [the
  integrations](https://metacpan.org/pod/Sentry::SDK#INTEGRATIONS).
  Backticks and `qx//` are only recorded in code compiled after
  `Sentry::SDK` was loaded: load it before the application's modules.
- **Uncaught exceptions** are reported, and exceptions of
  [`Mojo::IOLoop`](https://metacpan.org/pod/Mojo::IOLoop) callbacks.
- **CGI::Application applications without the plugin** send exceptions
  and spans once the SDK is initialized.
- **Spans of incoming sampled traces,** also with
  `traces_sample_rate => 0`: a service follows its caller's decision.
- **Failed outgoing HTTP requests:** a 5xx response of
  [`LWP::UserAgent`](https://metacpan.org/pod/LWP::UserAgent),
  [`HTTP::Tiny`](https://metacpan.org/pod/HTTP::Tiny),
  [`Mojo::UserAgent`](https://metacpan.org/pod/Mojo::UserAgent) or
  [`AnyEvent::HTTP`](https://metacpan.org/pod/AnyEvent::HTTP), and a
  [`GraphQL::Client`](https://metacpan.org/pod/GraphQL::Client) response
  with errors, is an error event of its own. Code that already reports
  such failures itself now reports them twice: drop one, or narrow
  `failed_request_targets` and `failed_request_status_codes`. Headers and
  query values only with `send_default_pii`.
- **The modules loaded** and their versions, with every error
  ([`Sentry::Integration::Modules`](https://metacpan.org/pod/Sentry::Integration::Modules)).

```perl
Sentry::SDK->init({
  auto_session_tracking   => 0,
  include_local_variables => 0,
  capture_failed_requests => 0,
  disabled_integrations   => ['Sentry::Integration::HttpTiny', 'Sentry::Integration::Modules'],
});
```

## Own integrations

Integrations declare their wrappers in `install` with `patch` instead of
patching in `setup_once`, and add to events in `process_event` instead of
a global event processor. SDK classes are no longer
[`Mojo::Base`](https://metacpan.org/pod/Mojo::Base) objects; inherit with
`use parent`. Constructors die on unknown arguments (declare own ones in a
class method `arguments`); `name` is a method, `initialized` is gone, and
so is `Sentry::Integration::CaptureWarn`. Spans and breadcrumbs go
through `$integration->instrumentation`, which scrubs what it records. See
[`Sentry::Integration::Base`](https://metacpan.org/pod/Sentry::Integration::Base)
and [`Sentry::Instrumentation`](https://metacpan.org/pod/Sentry::Instrumentation).

```perl
use parent 'Sentry::Integration::Base';

sub install ($self) {
  $self->patch('Foo', 'Foo', 'fetch', sub ($integration, $orig, @args) {
    $integration->instrumentation->add_breadcrumb({ message => 'fetch' });
    return $orig->(@args);
  });
}
```

Own transports implement `send_envelope` instead of `send` and are passed
as an object with the option `transport`.

## Tests

Instead of patching `capture_exception`, reading hub scopes or mocking the
transport, tests capture what would be sent with
[`Sentry::Test`](https://metacpan.org/pod/Sentry::Test). Spans are in
`spans` and `root_spans` (one per request). Events carry their
breadcrumbs as `{ values => [...] }`; hooks still get a list.

```perl
use Sentry::Test;

my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
# ... run the code under test
is $sentry->events->[0]{exception}{values}[-1]{type}, 'My::Error';
is $sentry->root_spans->[0]{name}, 'GET /users/:id';
Sentry::Test->stop;
```

## From 2.0.0

2.1.0 changes some of what 2.0.0 introduced. The details are in
[Changes](Changes).

- Tracing sends spans instead of transactions: Sentry 26.8 or newer, also
  self-hosted. `start_transaction`, `Sentry::Tracing::Transaction`,
  `start_child` and `finish` are gone; use `start_span` and `end`
  ([more](#tracing)). The options `before_send_transaction`,
  `ignore_transactions` and `max_spans` are gone: use `before_send_span`
  and `ignore_spans`. Event processors no longer get transactions.
- `before_send` no longer drops traces: see
  [Dropping requests from tracing](#dropping-requests-from-tracing).
- [`Sentry::Test`](https://metacpan.org/pod/Sentry::Test) has `spans`,
  `root_spans` and `last_root_span` instead of `transactions` and
  `last_transaction`.
- `traces_sampler` returns a number; booleans sample nothing. A string in
  `trace_propagation_targets` matches URLs containing it, no longer a host
  or URL prefix.
- `capture_feedback` takes `contact_email` instead of `email`;
  `max_request_body_size` takes `none` instead of `never`.
- `Sentry::Severity` has constants instead of class methods
  ([more](#hooks-and-capturing)); `add_feature_flag` takes booleans only.
- `init` dies on invalid option values, also of `SENTRY_*` variables,
  instead of falling back to the default; `CGI::Application::Plugin::Sentry`
  then serves requests without Sentry ([more](#options-and-debugging)).
  `init` also reads `SENTRY_DIST`, `SENTRY_SERVER_NAME`,
  `SENTRY_SAMPLE_RATE` and `SENTRY_ENABLE_LOGS`. Constructors of SDK
  classes die on unknown arguments. An integration passed as instance
  needs its class loaded first.
- `enable_logs` takes the logging integrations to send logs of instead of
  a flag, as the logs spec wants an opt-in per integration:
  `enable_logs => 1` becomes `enable_logs => ['Log4perl', 'MojoLog']` (or
  the one the application uses), `SENTRY_ENABLE_LOGS=1` becomes
  `SENTRY_ENABLE_LOGS=Log4perl,MojoLog`. `init` dies on a true value or an
  unknown name. `Sentry::SDK->logger` never needed the option.
- Hooks and processors: `before_send` and event processors get stack
  traces as hashes, not objects, and no
  `contexts.trace.dynamic_sampling_context`; events carry breadcrumbs as
  `{ values => [...] }` (also in `Sentry::Test`). Processors run in the
  order of the spec's event pipeline (those of the scopes before the
  integrations and global ones, `ignore_errors` after them); one that dies
  drops the event. `Sentry::Scope->apply_to_event` applies only the data of
  the scope, `Sentry::Client->apply_integrations` is gone. An active span
  forks the current scope. Without an active client, `configure_scope`
  does not call its callback.
- Mojolicious string exceptions have the type `Error`, no longer
  `Mojo::Exception`: adapt `ignore_errors` and hooks testing that type.
- `Sentry::Scope->set_scopes` is gone: use
  [`Sentry::Scope::Context`](https://metacpan.org/pod/Sentry::Scope::Context)
  (`enter` and `restore`) or `use_scopes`.
- Own integrations override `process_event` instead of adding a global
  event processor in `setup_once`, which gets no arguments. Their
  building blocks moved: `Sentry::Integration::Patcher` to
  [`Sentry::Instrumentation::Patcher`](https://metacpan.org/pod/Sentry::Instrumentation::Patcher),
  `Sentry::Web::*` to `Sentry::Instrumentation::Web::*`,
  `Sentry::Integration::CacheSpan` to
  [`Sentry::Instrumentation::Cache`](https://metacpan.org/pod/Sentry::Instrumentation::Cache);
  the span and breadcrumb helpers of `Sentry::Integration::Base` are
  methods of `$integration->instrumentation`. `record` of
  [`Sentry::Integration::Logging`](https://metacpan.org/pod/Sentry::Integration::Logging)
  takes key-value pairs.
- `Sentry::Client->update_callbacks`, `Sentry::Options->with`, `force`,
  `with_forced` and `last_given` are gone; `Client->integrations` is an
  internal object (`Sentry::Internal::Client::Integrations`).
- What Sentry shows changes: database span names hold the parameterized
  query (literals as `?`), span attributes use Sentry's keys (e.g.
  `code.file.path`, `url.full`, `db.query.parameter.<position>`; the query
  source of slow database spans is `code.function.name`, fully qualified,
  instead of `code.function` and `code.namespace`),
  `OPTIONS` requests are not traced, errors carry the loaded modules,
  `capture_message` with `attach_stacktrace` sends a synthetic exception,
  Archive::Zip spans are named `[Filtered].zip` without
  `send_default_pii`, instead of the file's name,
  CGI::Application requests are named after method, class and run mode
  (`GET My::App#show`), and exceptions of the logging integrations have
  the mechanism of their origin (e.g. `auto.log.log4perl`). Adapt searches
  and alerts on the old names. Issues of DBI errors, template errors,
  Mojolicious string exceptions and frames grouped by source line regroup
  once.
- What the application sets itself (`set_user`, `set_extra`, contexts,
  `add_breadcrumb`, span attributes, logs, metrics) is no longer scrubbed,
  as the
  [spec](https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing)
  demands: filter it in `before_send` and its kin.
- Outgoing HTTP requests answered with a 5xx status now also become an
  `HTTPClientError` event (`capture_failed_requests`, on by default; without
  `send_default_pii` without headers and query values). If your
  application reports such failures itself, it reports them twice: narrow
  `failed_request_targets` or `failed_request_status_codes`, or set
  `capture_failed_requests => 0` ([more](#new-data-by-default)).
