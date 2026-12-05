# Upgrading from Sentry::SDK 1.x to 2.0

2.0 reworks most of the SDK to follow Sentry's current protocol and the
behavior of the official SDKs. Much of that changes what your application
sends to Sentry, some of it how you configure and call the SDK. This guide
lists every incompatible change with what to do about it; the
[Changes](Changes) file lists all changes, new features included, and
[`Sentry::SDK::Manual`](https://metacpan.org/pod/Sentry::SDK::Manual)
shows the setup for each kind of application.

Most applications only need the [checklist](#checklist). The sections
after it go through every change by topic.

## Checklist

1. **Perl 5.30** or newer is required. Stay with 1.x on older perls.
2. **`Sentry::Hub` is gone.** Replace hub calls with the
   [`Sentry::SDK`](https://metacpan.org/pod/Sentry::SDK) functions, see
   [Scopes](#scopes). Own integrations are written differently, see
   [Own integrations](#own-integrations).
3. **Transactions go through `before_send` only without
   `before_send_transaction`.** This 1.x behaviour is deprecated and goes
   away in 3.0: move code that handles transactions to
   `before_send_transaction`.
4. **Request data is private by default.** Cookies, client IPs and the
   process environment are no longer sent; set `send_default_pii => 1` if
   you need cookies and IPs. The DBI integration records bind values only
   with `record_sql_params => 1`.
5. **Issues may be regrouped.** Stack frames, exception types and values
   changed: known errors may open new issues once. Check alerts and
   fingerprint rules that match exception types, values or frames.
6. **Transaction and span names changed.** Mojolicious transactions are
   named `GET /users/:id`, CGI::Application ones `My::App#show`; span
   operations follow Sentry's conventions (`db`, `http.client`,
   `template.render`). Adapt searches, alerts and dashboards.
7. **The envelope endpoint is used.** Proxies or firewalls that only let
   `/api/<project>/store/` pass must allow `/api/<project>/envelope/`.
8. **Debug output** is enabled with `SENTRY_DEBUG`, not `DEBUG`, and goes
   to STDERR.
9. **Processes that end with `POSIX::_exit` or `exec`** call
   `Sentry::SDK->flush` first.
10. **More is sent by default.** With a `release`, sessions for release
    health; the values of local variables in stack traces; spans and
    breadcrumbs of many more modules. See
    [New data sent by default](#new-data-sent-by-default).

## Requirements and dependencies

- **Perl 5.30** or newer (was 5.24.1).
- [`Mojolicious`](https://metacpan.org/pod/Mojolicious) is no longer
  required, only recommended (8.0 or newer) for the Mojolicious plugin and
  integrations. Mojolicious applications bring it along; others no longer
  install it.
- [`HTTP::Tiny`](https://metacpan.org/pod/HTTP::Tiny) 0.076 or newer is
  required (the one of Perl 5.30 will do: the SDK always verifies
  certificates). [`IO::Socket::SSL`](https://metacpan.org/pod/IO::Socket::SSL)
  and [`Net::SSLeay`](https://metacpan.org/pod/Net::SSLeay) are required
  for https DSNs. [`PadWalker`](https://metacpan.org/pod/PadWalker) (XS, no
  dependencies of its own, Debian package `libpadwalker-perl`) is required
  for the values of local variables in stack traces. JSON is encoded with
  [`Cpanel::JSON::XS`](https://metacpan.org/pod/Cpanel::JSON::XS) if
  installed, else with the core module
  [`JSON::PP`](https://metacpan.org/pod/JSON::PP).
- No longer runtime dependencies: `HTTP::Status` (with HTTP-Message, URI
  and others), `Try::Tiny`, `Clone`, `Readonly`, `UUID::Tiny`,
  `IO::Socket::Socks`, `Net::DNS::Native` and `Role::Tiny` (some are
  still needed to run the SDK's tests). If your application uses them
  without declaring them, add them to its own dependencies:

  ```perl
  # cpanfile of the application
  requires 'Try::Tiny';
  ```

## Sending

### Envelopes instead of the store endpoint

All events are sent to the envelope endpoint
(`/api/<project>/envelope/`), and the SDK identifies itself as
`sentry.perl/<version>`. Allow the endpoint in proxies and firewalls that
filter paths. Self-hosted Sentry needs version 20.6.0 or newer.

### When events are sent

1.x sent every event with
[`Mojo::UserAgent`](https://metacpan.org/pod/Mojo::UserAgent). 2.0 sends
outside of a running [`Mojo::IOLoop`](https://metacpan.org/pod/Mojo::IOLoop)
with `HTTP::Tiny` and the application waits for Sentry, at most
`http_timeout` seconds (default 2). Requests of CGI::Application and of
the Plack middleware hold their events back until the response is
complete, mod_perl sends them after the response; servers with persistent
workers (FastCGI loops, PSGI servers) hand them to a sender process of
each worker, and the Mojolicious daemons send in their event loop. Pending
events are sent at exit within `shutdown_timeout` (default 2), which is
also the default timeout of `flush` and `close`. See
[`Sentry::SDK`, SENDING](https://metacpan.org/pod/Sentry::SDK#SENDING).

Exits that skip `END` blocks lose pending events:

```perl
# 1.x
POSIX::_exit(0);

# 2.0
Sentry::SDK->flush;
POSIX::_exit(0);
```

The sender process costs some 20 to 30 MB resident per worker. To keep
sending in the worker:

```perl
# 2.0
Sentry::SDK->init({ background_sender => 0 });
```

### Certificates and proxies

Certificates are always verified, also with `MOJO_INSECURE`;
`MOJO_CA_FILE` is no longer read. Redirects are never followed. Proxies
are taken from the environment of the DSN's scheme (`https_proxy`,
`http_proxy`, `all_proxy`, `no_proxy`), which Mojo::UserAgent ignored, or
from the new options. `HTTP_PROXY` is not read in CGI requests, where
clients can set it (`CGI_HTTP_PROXY` takes its place). Only `http://`
proxies work; others are ignored with a warning.

```sh
# 1.x
MOJO_CA_FILE=/etc/ssl/my-ca.pem
```

```perl
# 2.0
Sentry::SDK->init({ ca_certs => '/etc/ssl/my-ca.pem' });

# A proxy of the environment must not be used for Sentry
Sentry::SDK->init({ https_proxy => '' });
```

### Own transports

`Sentry::Transport::Http` sends envelopes (`send_envelope`) instead of
events (`send`), and the client's transport is the public
`Sentry::Client->transport` instead of `_transport`. Transports are
passed with the option `transport` and get their own settings from their
constructor:

```perl
# 1.x
$client->_transport->send($event);

# 2.0: capture the event, which also applies scopes, sampling and hooks
Sentry::SDK->capture_event($event);

# Own transport: implement send_envelope, pass an instance
Sentry::SDK->init({ transport => My::Transport->new(endpoint => $url) });
```

Tests of applications capture with
[`Sentry::Test`](https://metacpan.org/pod/Sentry::Test) instead of
mocking the transport.

## Privacy and request data

### Personal data only with `send_default_pii`

Request data no longer contains the process environment (only
`SERVER_NAME` and `SERVER_PORT`), cookies, client IP headers or
`REMOTE_ADDR`. Credentials (authorization headers, and parameters, headers
and cookies named like passwords, tokens, sessions, keys...) are always
`[Filtered]`. URLs are sent without fragment.

```perl
# 2.0: cookies, client IPs and the headers of authenticating proxies
Sentry::SDK->init({ send_default_pii => 1 });
```

or `SENTRY_SEND_DEFAULT_PII=1` in the environment of one application.
Values of the environment you need go into tags or contexts:

```perl
# 2.0
Sentry::SDK->set_context(deployment => { pool => $ENV{POOL_NAME} });
```

Further names to filter go into `denylist`:

```perl
# 2.0
Sentry::SDK->init({ denylist => ['customer_number'] });
```

### Data the application sets is filtered, too

1.x sent `extra`, `user` and breadcrumb data unfiltered. 2.0 filters
credentials (and, without `send_default_pii`, keys such as `ip_address`)
there and in span data and a request set on an event; keys named like
headers (e.g. `HTTP_COOKIE` in a copy of `%ENV`) are treated like those
headers. If data is filtered that must not be, turn this scrubbing off
(the request data the SDK collects is still scrubbed), or pass an object
of your own with an `event` method:

```perl
# 2.0
Sentry::SDK->init({ event_scrubber => 0 });
```

### Request fields

The URL is sent without query string; query parameters are in
`query_string`, form parameters in `data` (limited by
`max_request_body_size`, default `medium`, 10 KB). The CGI::Application
plugin sends JSON bodies decoded and filtered, other bodies never. Header
names are written as in HTTP (`User-Agent`, `Content-Type`) instead of
their CGI variable names (`HTTP_USER_AGENT`). Transactions only carry
method, URL, query string and the headers `Accept`, `Content-Length`,
`Content-Type`, `Host`, `Referer`, `User-Agent` and `X-Request-ID`;
errors get all of it. Mojolicious events carry no `SERVER_NAME` in `env`,
and the port is the one of the request's connection.

```perl
# 1.x
before_send => sub ($event, $hint) {
  my $agent = $event->{request}{headers}{HTTP_USER_AGENT};
  ...
}

# 2.0
before_send => sub ($event, $hint) {
  my $agent = $event->{request}{headers}{'User-Agent'};
  ...
}
```

### SQL bind values

```perl
# 2.0: bind values in DBI spans and breadcrumbs, as in 1.x
Sentry::SDK->init({ record_sql_params => 1 });
```

## Issue grouping

Sentry groups errors by exception type, value and stack frames. The
following changes may open new issues for known errors, once.

- **Frames follow Sentry's protocol:** `filename` instead of `file_name`,
  relative to `project_root` (or, for modules of libraries, to their
  library directory). `function` is the subroutine containing the line,
  not the one called there; code outside of subroutines has none. Frames
  in perl's library directories, local::lib and Carton's
  `local/lib/perl5` are never `in_app`.
- **Scripts have no module:** frames of package `main`, of `.psgi` files
  and of [`ModPerl::Registry`](https://metacpan.org/pod/ModPerl::Registry),
  [`ModPerl::PerlRun`](https://metacpan.org/pod/ModPerl::PerlRun) or
  [`CGI::Compile`](https://metacpan.org/pod/CGI::Compile) scripts are
  grouped by the file's base name, not by a wrapper module shared by all
  scripts or a package named after the full path. Mojolicious templates
  are named like the template (`x.html.ep`).
- **No frames for `eval` blocks,** and none inside `Carp` for `croak` and
  `confess`.
- **`project_root`** (default: the working directory at `init`;
  Mojolicious applications: their home) decides what is application code.
  `MOJO_HOME` is no longer read by the SDK itself.
- **String exceptions** have the type `Error` instead of
  `Mojo::Exception`. Values lose the trailing newline and appended stack
  traces (`Carp::confess`, `Devel::StackTrace`) or source context; objects
  are described by their `message` method.
- **Unblessed references** (`die { code => 42 }`) are reported with their
  type (`HASH`) and a dump of three levels.
- **`max_value_length`** defaults to 8192 instead of 250 and applies to all
  strings of an event.

```perl
# 2.0: a daemon that changes to /: tell the SDK where the application is
Sentry::SDK->init({ project_root => '/opt/my-app' });
# or, independent of directories
Sentry::SDK->init({ in_app_include => ['My::App'] });

# The old grouping of long messages
Sentry::SDK->init({ max_value_length => 250 });
```

```perl
# 1.x
before_send => sub ($event, $hint) {
  $event->{fingerprint} = ['timeout']
    if $event->{exception}{values}[0]{type} eq 'Mojo::Exception'
    && $event->{exception}{values}[0]{value} =~ /timeout/;
  return $event;
}

# 2.0: strings have type Error; the captured exception is the last value,
# causes come before it
before_send => sub ($event, $hint) {
  my $exception = $event->{exception}{values}[-1];
  $event->{fingerprint} = ['timeout']
    if $exception->{type} eq 'Error' && $exception->{value} =~ /timeout/;
  return $event;
}
```

Adapt fingerprint rules and alerts in Sentry that match frames
(`file_name`), exception types or values the same way.

## Scopes

### Three scopes instead of a hub with a stack

Data lives in the global scope (the process), the isolation scope (one per
request or job) and the current scope (one per `with_scope` block, holding
the active span). `configure_scope`, `add_breadcrumb` and the new
`set_tag`, `set_user` etc. write to the isolation scope. Scopes are
switched with `local`, so leaving a block restores them, also by an
exception. See
[`Sentry::SDK`, SCOPES](https://metacpan.org/pod/Sentry::SDK#SCOPES).

### `Sentry::Hub` is removed

| 1.x | 2.0 |
|---|---|
| `Sentry::Hub->get_current_hub` | not needed: use `Sentry::SDK` |
| `Sentry::Hub->init(\%attributes)` | gone; initialize with `Sentry::SDK->init(\%options)` |
| `$hub->client` | `Sentry::SDK->get_client`, never undef (a no-op client before `init` and without DSN): test `Sentry::SDK->get_client->is_active` instead |
| `$hub->bind_client($client)` | `Sentry::SDK->get_global_scope->set_client($client)` |
| `$hub->get_current_scope`, `$hub->get_scope` | `Sentry::SDK->get_current_scope`, or `get_isolation_scope` for data of the request |
| `$hub->configure_scope($cb)` | `Sentry::SDK->configure_scope($cb)` |
| `$hub->push_scope` / `pop_scope` | `Sentry::SDK->with_scope($cb)`, or `with_isolation_scope($cb)` around a request or job |
| `$hub->with_scope($cb)` | `Sentry::SDK->with_scope($cb)` |
| `$hub->run($cb)` | call the code directly |
| `$hub->scopes`, `$hub->reset` | gone (no stack) |
| `$hub->capture_message` / `capture_exception` / `capture_event` | `Sentry::SDK->capture_*`, or `Sentry::SDK->get_current_scope->capture_*` to pass a hint |
| `$hub->add_breadcrumb` | `Sentry::SDK->add_breadcrumb` |
| `$hub->start_transaction` | `Sentry::SDK->start_transaction` |
| `$hub->sample` | gone: `start_transaction` samples |

```perl
# 1.x
my $hub = Sentry::Hub->get_current_hub;
$hub->push_scope;
Sentry::SDK->configure_scope(sub ($scope) { $scope->set_tag(job => $id) });
eval { run_job(); 1 } or Sentry::SDK->capture_exception($@);
$hub->pop_scope;

# 2.0
Sentry::SDK->with_isolation_scope(sub ($scope) {
  Sentry::SDK->set_tag(job => $id);
  eval { run_job(); 1 } or Sentry::SDK->capture_exception($@);
});
```

Inside `with_scope`, `configure_scope` and the top-level setters write to
the isolation scope, so their data outlives the block. Change the scope
passed to the callback to keep data in the block:

```perl
# 1.x
Sentry::SDK->configure_scope(sub ($scope) { ... });    # inside push_scope/pop_scope

# 2.0
Sentry::SDK->with_scope(sub ($scope) {
  $scope->set_tag(batch => $id);
  Sentry::SDK->capture_message('batch failed');
});
```

### `Sentry::Hub::Scope` is `Sentry::Scope`

[`Sentry::Scope`](https://metacpan.org/pod/Sentry::Scope)'s `clone`
copies one level deep: nested values (a single context or breadcrumb) are
shared with the original. Copy them before changing them in a clone.
`clear_breadcrumbs` also hides the breadcrumbs the global and isolation
scope hold from events of the scope. `add_breadcrumb` no longer adds the
timestamp to the hash it gets, and returns the scope.

```perl
# 1.x
use Sentry::Hub::Scope;
my $clone = $scope->clone;
$clone->contexts->{order}{state} = 'failed';

# 2.0
use Sentry::Scope;
my $clone = $scope->clone;
$clone->set_context(order => { $scope->contexts->{order}->%*, state => 'failed' });
```

### Spans and transaction names on scopes

`configure_scope` passes the isolation scope, but the framework plugins
put the request's transaction on the current scope, which takes
precedence. Set your own spans on the current scope:

```perl
# 1.x
Sentry::SDK->configure_scope(sub ($scope) { $scope->set_span($transaction) });

# 2.0
Sentry::SDK->get_current_scope->set_span($transaction);
```

`set_transaction_name` renames the transaction of the scope's span, with
source `custom`, which the framework plugins keep; a name set before the
transaction started no longer applies to it. Set the name once the
transaction runs, or pass it to `start_transaction`:

```perl
# 1.x
Sentry::SDK->configure_scope(sub ($scope) { $scope->set_transaction_name('import') });
my $transaction = Sentry::SDK->start_transaction({ op => 'task' });

# 2.0
my $transaction = Sentry::SDK->start_transaction({ name => 'import', op => 'task' });
Sentry::SDK->set_transaction_name('checkout');    # during a request
```

### Other scope changes

No change needed for these, unless code relied on the old behavior:

- Transactions are sent in the scopes they were started in, not in those
  in effect when they finish.
- Breadcrumbs of all scopes are merged in timestamp order.
- Calling `init` again flushes and closes the previous client.

### Own integrations

1.x integrations overrode `setup_once($self, $add_global_event_processor,
$get_current_hub)` and patched methods themselves. 2.0 integrations
declare their wrappers in `install` with `patch`, which waits until the
module is loaded and calls the wrapper only while the current client has
the integration enabled. The attribute `initialized` is gone. Constructors die on unknown arguments: declare
arguments of your own with `has` of `Sentry::Base`, or add their names in
a class method `arguments`.

```perl
# 1.x
package My::Integration::Foo;
use Mojo::Base 'Sentry::Integration::Base', -signatures;

sub setup_once ($self, $add_global_event_processor, $get_current_hub) {
  my $orig = \&Foo::fetch;
  no warnings 'redefine';
  *Foo::fetch = sub (@args) {
    $get_current_hub->()->add_breadcrumb({ message => 'fetch' });
    return $orig->(@args);
  };
}

# 2.0
package My::Integration::Foo;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use parent 'Sentry::Integration::Base';

sub arguments ($class) { ($class->SUPER::arguments, qw(prefix)) }

sub install ($self) {
  $self->patch('Foo', 'Foo', 'fetch', sub ($integration, $orig, @args) {
    $integration->add_breadcrumb({ message => 'fetch' });
    return $orig->(@args);
  });
}

1;
```

Event processors that a 1.x integration added with
`$add_global_event_processor` ran for every client. An integration now
overrides `process_event`, which only the clients using it call, with the
client capturing the event; `setup_once` gets no arguments:

```perl
sub process_event ($self, $event, $hint, $client) {
  $event->{tags}{queue} = current_queue() // return $event;
  return $event;    # or undef to drop it
}
```

SDK objects are no longer
[`Mojo::Base`](https://metacpan.org/pod/Mojo::Base) objects: subclasses
of SDK classes inherit with `use parent`, and Mojo::Base methods such as
`tap` or `with_roles` are gone. Attributes made with Mojo::Base's `has`
are no constructor arguments of an integration; list them in `arguments`.
`setup($client)` (per client, at every `init`) and `missing_dsn_hint` are
new hooks. See
[`Sentry::Integration::Base`](https://metacpan.org/pod/Sentry::Integration::Base).

## Framework plugins

### Mojolicious

- [`Mojolicious::Plugin::SentrySDK`](https://metacpan.org/pod/Mojolicious::Plugin::SentrySDK)
  initializes the SDK when it is registered instead of in
  `before_server_start`, so commands and job workers report as well.
  Without options it keeps a client the application initialized itself.
- Every request runs in its own scopes for the whole dispatch cycle and its
  callbacks (promises, timers, non-blocking requests). Breadcrumbs and
  spans recorded outside of requests are not attached to events of
  requests. Workarounds that copied request data into callbacks can go.
- Exceptions are captured in the `reply.exception` helper, which also
  covers rejected promises. **Register the plugin first:** a
  `reply.exception` helper defined later (by the application or another
  plugin) replaces the one that captures, and hooks registered earlier run
  outside of the request's scopes.
- Every request but those of static files gets a transaction, also those
  that reach no action (404), named after method and route
  (`GET /users/:id`) or, without route, method and path.

```perl
# 1.x
plugin SentrySDK => { dsn => $dsn };    # transaction "/users/:id"

# 2.0: first plugin; commands that must not report get no DSN
plugin SentrySDK => { dsn => app->mode eq 'production' ? $dsn : '' };

# Unwanted transactions
plugin SentrySDK => {
  dsn                 => $dsn,
  traces_sample_rate  => 0.1,
  ignore_transactions => [qr{\AGET /(?:health|not-found)\z}],
};

# Other callbacks of a request, e.g. WebSocket messages
$c->on(message => sub ($c, $message) {
  $c->sentry->run_in_scope(sub ($scope) { ... });
});
```

Searches, alerts, dashboards and `ignore_transactions` patterns using the
old names (`/users/:id`) must be adapted.

### CGI::Application

- [`CGI::Application::Plugin::Sentry`](https://metacpan.org/pod/CGI::Application::Plugin::Sentry)
  initializes the SDK at the first request and again only when
  `sentry_options` or the `SENTRY_*` variables change, instead of in every
  `cgiapp_init`, and no longer resets the scopes. Every request runs in
  scopes of its own.
- Transactions are named after class and run mode (`My::Article#show`)
  instead of method and run mode (`GET show`).
- The tags `runtime` and `server_name` and the breadcrumbs `prerun` and
  `postrun` are gone; `server_name` is an attribute of every event, the
  runtime a context.
- Exceptions `error_mode` answers with a redirect or a client error (3xx,
  4xx) are no longer captured. Exceptions outside of run modes that end
  `run` (e.g. in `cgiapp_prerun` or `teardown`) are captured as unhandled.
- A run mode the application lacks names the transaction and the tag
  `runmode` `AUTOLOAD` (`<unknown>` without one); the requested run mode
  is in the context `cgiapp`.
- The plugin's callbacks are added to every application object, so they
  run before `cgiapp_prerun`. What an application overriding `run` does
  around the inherited `run` happens in the scopes of the process.
- Applications that call `Sentry::SDK->init` and run CGI::Application
  subclasses without the plugin now send their transactions and
  exceptions (see
  [`Sentry::Integration::CGIApplication`](https://metacpan.org/pod/Sentry::Integration::CGIApplication)).

```perl
# 2.0: still report exceptions error_mode answers with 404
sub error_mode ($self, $error) {
  Sentry::SDK->capture_exception($error) if $error =~ /unexpected/;
  $self->header_props(-status => 404);
  return $self->tt_process('not_found.tt');
}

# 1.x closures over the application object, created per request, keep
# working. Optionally, 2.0 passes the application object in the hint:
$self->param(sentry_options => {
  before_send => sub ($event, $hint) {
    my $c = $hint->{cgiapp} or return $event;
    $event->{tags}{customer} = $c->param('customer');
    return $event;
  },
});
```

Set request data such as the user in `cgiapp_prerun` or later, not in
`cgiapp_init`. Adapt searches and alerts that use the transaction names
or the tags `runtime` and `server_name`. Lower `traces_sample_rate` if the
transactions of applications without the plugin are unwanted.

## Integrations and tracing

### Span operations and data

| | 1.x | 2.0 |
|---|---|---|
| SQL statements | op `sql.query`, data `args` (the bind values) | op `db` (`db.lock` for statements on locks), data `db.system.name`, `db.driver.name`, `db.namespace`, `db.query.text`, `server.address`, `server.port`, `db.response.returned_rows`; bind values only with `record_sql_params`, as `db.params` |
| DBI connections | | span `connect` (op `db`) with `db.user`, never the password |
| Database transactions | | spans `BEGIN`, `COMMIT`, `ROLLBACK` (op `db`, `db.operation.name`) of `begin_work`, `commit`, `rollback` and `AutoCommit`; DBIx::Class `txn_do` as span (op `db.sql.transaction`) around them, savepoints as spans `SAVEPOINT …` |
| Database spans of all integrations | | the attribute names sentry-python 3 sends (`db.system.name`, `db.operation.name`, `db.collection.name`, `db.namespace`, `db.query.text`), not the deprecated `db.operation`, `db.name`; `db.system.name` also as `db.system`, which older (self-hosted) Sentry versions read |
| LWP::UserAgent | op `http` | op `http.client` |
| Mojo templates | op `mojo.template`, named `template "x.html.ep" from DATA section` | op `template.render`, named `x.html.ep` |
| HTTP spans and breadcrumbs | | `url` (without query), `http.query`, `http.request.method`, `http.response.status_code` |
| Breadcrumbs | | category `query` for SQL (statement as message), `http` for HTTP |

```perl
# 1.x
before_send_transaction => ...    # did not exist: before_send got transactions
my @queries = grep { $_->{op} eq 'sql.query' } $event->{spans}->@*;

# 2.0
before_send_transaction => sub ($transaction, $hint) {
  my @queries = grep { $_->{op} eq 'db' } $transaction->{spans}->@*;
  ...;
  return $transaction;
},
```

Adapt dashboards and alerts that use the old operations the same way.

### Integrations

- Integrations only record while the current client has them enabled:
  nothing is recorded without a client.
- [`Sentry::Integration::DieHandler`](https://metacpan.org/pod/Sentry::Integration::DieHandler)
  no longer turns string exceptions into `Mojo::Exception` objects, and
  calls a die handler installed before it. Exceptions nobody catches are
  now reported.
- The LWP::UserAgent integration instruments `simple_request`: every
  request of a redirect chain gets its own span.
- The Mojo::UserAgent integration records non-blocking requests when the
  response arrives, in the scope in effect when the request was started.
- The new Mojo::IOLoop integration captures exceptions of event loop
  callbacks, which Mojo::IOLoop only warned about.
- `Sentry::Integration::CaptureWarn`, an empty stub, is gone.

```perl
# 1.x: $@ was a Mojo::Exception
eval { might_die() };
warn $@->message if $@;

# 2.0: string exceptions stay strings
eval { might_die() };
warn ref $@ ? $@->message : $@ if $@;

# 2.0: errors of event loop callbacks only as warnings, as in 1.x
Sentry::SDK->init({
  integrations => [Sentry::Integration::MojoIOLoop->new(capture_errors => 0)],
});

# 2.0: uncaught exceptions not reported
Sentry::SDK->init({
  integrations => [Sentry::Integration::DieHandler->new(capture_uncaught => 0)],
});
```

### Transactions

- Transactions contain no breadcrumbs, no unfinished child spans and no
  spans beyond `max_spans` (default 1000).
- The tags `__sentry_samplingMethod` and `__sentry_sampleRate` are gone;
  the values are the attributes `sampling_method` and `sample_rate` of the
  transaction.
- Without a DSN, `start_transaction` returns an unsampled transaction
  instead of `undef`.
- Services continue the traces of incoming requests and follow the
  caller's sampling decision, also with `traces_sample_rate => 0`.
- `span_id`, `trace_id` and `parent_span_id` are objects that stringify
  to the hex values and compare with `eq` as before.
- `Sentry::Tracing::Span->request` (of child spans) and
  `Sentry::Tracing::Transaction->context` are gone: only a transaction's
  request was ever sent, and it still is (`request` of
  `start_transaction` or of the transaction).
- `Sentry::Tracing::Transaction->set_name` takes a source, `custom` by
  default.

```perl
# 1.x
my $transaction = Sentry::SDK->start_transaction({ name => 'import', op => 'task' });
if ($transaction) { ... }
my $tag = $transaction->tags->{__sentry_sampleRate};
my $json = encode_json({ trace => $transaction->trace_id });

# 2.0
my $transaction = Sentry::SDK->start_transaction({ name => 'import', op => 'task' });
Sentry::SDK->get_current_scope->set_span($transaction);
my $span = $transaction->start_child({ op => 'db' });
...;
$span->finish;          # before the transaction, or it is not sent
$transaction->finish;
my $json = encode_json({ trace => "${\ $transaction->trace_id }" });
my $rate = $transaction->sample_rate;

# Send no transactions at all, also not for sampled callers: no rate
Sentry::SDK->init({ dsn => $dsn });

# More spans per transaction
Sentry::SDK->init({ traces_sample_rate => 0.1, max_spans => 5000 });
```

### New data sent by default

1.x sent errors and transactions. 2.0 also sends, without configuration:

- **Sessions** for [release health](https://metacpan.org/pod/Sentry::SDK#RELEASE-HEALTH),
  if a `release` is set (`SENTRY_RELEASE`): one per request, counted per
  minute, or one per run of a script (not of the commands of a
  Mojolicious application). They are rate limited like other
  data and shown in Sentry's release views.
- **Local variables** of the frames of exceptions, with
  [`PadWalker`](https://metacpan.org/pod/PadWalker), a new dependency.
  Variables named like credentials are filtered, others, e.g. `$email`,
  are sent as they are, also without `send_default_pii`, as in
  sentry-python. Review what your exceptions see before upgrading
  applications handling sensitive data.
- **Spans and breadcrumbs of more modules**, each once the application
  loads it: [`DBI`](https://metacpan.org/pod/DBI) connections, commands
  run with backticks, [`IPC::Open3`](https://metacpan.org/pod/IPC::Open3)
  and [`IPC::Cmd`](https://metacpan.org/pod/IPC::Cmd),
  [`HTTP::Tiny`](https://metacpan.org/pod/HTTP::Tiny),
  [`SOAP::Lite`](https://metacpan.org/pod/SOAP::Lite),
  [`Net::FTP`](https://metacpan.org/pod/Net::FTP),
  [`Net::SMTP`](https://metacpan.org/pod/Net::SMTP),
  [`MIME::Lite`](https://metacpan.org/pod/MIME::Lite),
  [`HTML::Template`](https://metacpan.org/pod/HTML::Template),
  [`XML::LibXSLT`](https://metacpan.org/pod/XML::LibXSLT),
  [`Image::Magick`](https://metacpan.org/pod/Image::Magick),
  `Graphics::Magick`,
  [`Net::Amazon::S3`](https://metacpan.org/pod/Net::Amazon::S3),
  [`DBIx::Class`](https://metacpan.org/pod/DBIx::Class),
  [`MongoDB`](https://metacpan.org/pod/MongoDB),
  [`Search::Elasticsearch`](https://metacpan.org/pod/Search::Elasticsearch),
  [`Net::LDAP`](https://metacpan.org/pod/Net::LDAP),
  [`Archive::Zip`](https://metacpan.org/pod/Archive::Zip) and others (see
  [the integrations](https://metacpan.org/pod/Sentry::SDK#INTEGRATIONS)).
  More spans per transaction may reach `max_spans` sooner.

```perl
# 2.0: no sessions, no local variables, no spans of commands and HTTP::Tiny
Sentry::SDK->init({
  auto_session_tracking   => 0,
  include_local_variables => 0,
  disabled_integrations   => [
    'Sentry::Integration::Subprocess',
    'Sentry::Integration::HttpTiny',
  ],
});
```

### Commands and `readpipe`

Loading `Sentry::SDK` installs an override of `readpipe`
(`CORE::GLOBAL::readpipe`), through which backticks and `qx//` are
recorded. It is installed also when the SDK is never initialized or the
subprocess integration is disabled, and then only calls perl's
`readpipe`; return values, `$?`, `$!` and warnings stay as they were,
except that perl's warning about an undefined command no longer names
the variable. It
only applies to code compiled after the SDK was loaded. An override your
code or tests installed before is called by it; one installed later
replaces it.

Commands started that way (and with `IPC::Open3` and `IPC::Cmd`) get the
current trace in the environment variables `SENTRY_TRACE` and
`SENTRY_BAGGAGE`. A Perl program using this SDK (or a Python one using
sentry-python) then continues the trace and follows its sampling
decision instead of its own `traces_sample_rate`.

## Capturing and hooks

- `before_send` gets transactions only as long as `before_send_transaction`
  is not set (deprecated, removed in 3.0). Once it is set, `before_send` is
  only called for errors and messages:

  ```perl
  # 1.x
  before_send => sub ($event, $hint) {
    return undef if ($event->{type} // '') eq 'transaction'
      && $event->{transaction} eq '/health';
    return $event;
  },

  # 2.0
  before_send_transaction => sub ($transaction, $hint) {
    return undef if $transaction->{transaction} eq 'GET /health';
    return $transaction;
  },
  # or simply
  ignore_transactions => ['/health'],
  ```

- `capture_message`, `capture_exception` and `capture_event` return
  `undef` when nothing was sent (no DSN, sampled out, dropped) and never
  throw. The last event id only changes for sent errors and messages.

  ```perl
  # 2.0
  my $id = Sentry::SDK->capture_exception($@);
  $c->stash(sentry_id => $id) if defined $id;
  ```

- The capture context (second argument) supports exactly `contexts`,
  `extra`, `fingerprint`, `level`, `tags` and `user`; other keys are
  ignored instead of being mapped to `set_<key>`.

  ```perl
  # 1.x
  Sentry::SDK->capture_message('slow', { transaction_name => 'import', level => 'warning' });

  # 2.0
  Sentry::SDK->with_scope(sub ($scope) {
    $scope->set_transaction_name('import');
    Sentry::SDK->capture_message('slow', { level => 'warning' });
  });
  ```

- `with_scope` rethrows exceptions of the callback instead of swallowing
  them, and returns the callback's result.

  ```perl
  # 1.x
  Sentry::Hub->get_current_hub->with_scope(sub ($scope) { risky() });

  # 2.0: catch what the callback may throw
  eval { Sentry::SDK->with_scope(sub ($scope) { risky() }); 1 } or warn $@;
  ```

## Options and API

- Options are validated at `init`: invalid values are replaced by the
  default and unknown options dropped, each with a warning on STDERR. Fix
  what is reported. `init` no longer changes the hash it gets.
- `get_options` of the client returns an immutable
  [`Sentry::Options`](https://metacpan.org/pod/Sentry::Options) with every
  option: changing a value or reading an unknown name dies.

  ```perl
  # 1.x
  Sentry::Hub->get_current_hub->client->get_options->{release} = $release;

  # 2.0: options go to init
  Sentry::SDK->init({ release => $release });
  my $release = Sentry::SDK->get_client->get_options->{release};
  ```

- `Sentry::Client->from_config` and `Sentry::Client->scope` (unused) are
  gone, as are the internal `Sentry::Util::around` and
  `restore_original`.

## Logging

- Debug output is enabled by `SENTRY_DEBUG` or the `debug` option, not by
  `DEBUG`, and takes context names with `*` instead of regexes. It goes to
  STDERR instead of STDOUT.

  ```sh
  # 1.x
  DEBUG='Sentry.*' perl script.pl

  # 2.0
  SENTRY_DEBUG=1 perl script.pl
  SENTRY_DEBUG='Tracing,Sentry::Transport::*' perl script.pl
  ```

- Warnings and errors of the SDK (Sentry unreachable, a failing
  integration, an invalid option) are always printed to STDERR, the same
  one at most once a minute.
- `init` warns about `http://` DSNs, except for localhost and private
  networks: events would travel unencrypted. Use an https DSN.
- `init` without a DSN warns in CGI and FastCGI requests and under
  mod_perl. `dsn => ''` turns the SDK off without a warning.
