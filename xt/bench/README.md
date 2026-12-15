# Benchmarks

What the SDK costs on the paths a production application runs through
often: a request in each of the supported frameworks, an error, a
breadcrumb, a database query, an outgoing HTTP request, a page of
included templates, a log line, and loading the SDK at all.

```sh
perl xt/bench/run.pl                 # everything, about 4 minutes
perl xt/bench/run.pl --only request  # the cases whose name matches
perl xt/bench/run.pl --list          # the cases and their modes
perl xt/bench/run.pl --relative-inc  # the SDK from a relative @INC entry
perl xt/bench/run.pl --help
```

Nothing goes over the network: the SDK sends to a transport that
serializes each envelope, as the HTTP transport does in the worker before
it hands the bytes to its sender process, and drops it
(`Bench::NullTransport`). HTTP::Tiny's socket code is stubbed.

## How it measures

Each case runs in a fresh process per mode and sample, since `init`
installs its integrations for the whole process. A sample first warms up
(caches, lazily loaded modules, the first request) and then times about
`--seconds` of operations. The modes of a case alternate, so that a
slower moment of the machine does not hit one mode only; the median of
`--runs` samples is reported, the spread as (max - min) / median.

| mode    | what                                                     |
|---------|----------------------------------------------------------|
| `bare`  | the application without the SDK                          |
| `off`   | the SDK loaded (plugin, middleware), but no DSN          |
| `rate0` | initialized, `traces_sample_rate` 0: errors only         |
| `rate1` | initialized, `traces_sample_rate` 1: every request traced |
| `on`    | initialized, where sampling does not matter              |
| `logs`  | initialized with `enable_logs => ['MojoLog']`             |

`--relative-inc` loads the SDK through `lib` instead of an absolute
path, as `perl -Ilib`, `plackup -Ilib` or Carton's `-Ilocal/lib/perl5`
do: file paths in stack traces then need the working directory.

The overhead is the difference to the first mode of a case, RSS the
resident set size at the end of the sample. The startup lines time
whole processes (`perl -e 1` against `perl -MSentry::SDK -e 1`).

Microseconds on one machine say little about another; the differences
between modes and between revisions of the SDK do. Compare revisions on
the same machine, with nothing else busy.

## Counting instructions

Time on a quiet machine still varies by about 1.5 % from run to run, too
much to tell whether a change costs 1 %. The instructions a process
executes vary by less than 0.1 %. `instructions.pl` counts them with
Valgrind's Cachegrind, per operation of every case and mode but `bare`,
for two revisions of the SDK, and fails when one costs more than
`BUDGET_PERCENT` (1 %) over the first. CI runs it for every pull request
that changes `lib/` or `xt/bench/`, against the revision it branched from,
and for every push to `master`, against the revision before.

```sh
xt/bench/instructions-docker master HEAD        # in Docker, e.g. on macOS
xt/bench/instructions-docker master . --only request
xt/bench/instructions-docker --release 2.2.1 master HEAD
perl xt/bench/instructions.pl master HEAD       # with Valgrind installed
perl xt/bench/instructions.pl --help
```

Steps of less than 1 % each still add up over a release cycle, so the same
job also compares with the latest release (`--release`, the highest tag
`X.Y.Z` the base contains) and fails above `RELEASE_BUDGET_PERCENT` (3 %).
HEAD is measured once for both tables, which the job summary shows. A cost
taken on purpose is accepted with a trailer in a commit message of the
change:

```text
Performance-accepted: spans of included templates carry their file name
```

For that change, both comparisons then only warn (`--warn`); once merged,
later changes are compared with the revision of `master` that merged it
instead of the release, until the next release.

A revision is anything git knows, or a directory with a `lib/` (`.`, the
working tree). Both run the cases of the checkout, so a changed case
measures both revisions alike. Each case runs once with `--ops`
operations and once with twice as many: the difference leaves out loading
the modules and the first operations. Hash seed and key order are fixed,
and the SDK's clock is frozen and moves on by 0.1 ms per operation
([`Sentry::Test::Clock`](https://metacpan.org/pod/Sentry::Test::Clock)):
batches and rate limits act alike however slowly Valgrind runs the
process. A case the base revision cannot run (a new case using a new API)
shows `no base` and does not fail.

Instructions are not time: a cache miss or a system call costs more than
its instructions say. Counts from different machines or perls do not
compare; the two revisions always run on the same.

## Profiling a case

```sh
perl -d:NYTProf xt/bench/case.pl request-psgi rate1 2
nytprofhtml --open
```

`case.pl CASE MODE [SECONDS]` runs one sample and prints the
microseconds per operation and the RSS in KiB.
