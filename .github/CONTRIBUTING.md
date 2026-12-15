# Contributing

## Formatting

The code is formatted with [`perlier`](https://metacpan.org/dist/Perlier)
1.3.0, the version the `cpanfile` pins; the CI job *perlier* runs
`perlier --check .`. Format before committing:

```sh
./format-all
```

It installs the pinned version into `local/` and runs `perlier --write .`
from the repository's root. Running perlier yourself, use version 1.3.0,
start it in the root (it reads `.perlierignore` from the working
directory) and leave `PERLIER_PRINT_WIDTH` unset (it overrides the width of
`.editorconfig`).

perlier formats the Perl examples in POD as well: a verbatim block is Perl
unless a `=for highlighter language=...` before it says otherwise (it
applies until the next one). Mark examples that are no Perl, such as shell
or Apache configuration, or perlier warns about them.

Commits that only reformat are listed in `.git-blame-ignore-revs`; to have
`git blame` skip them:

```sh
git config blame.ignoreRevsFile .git-blame-ignore-revs
```

## Tests

Tests check what users of a module see: its public methods and functions,
and what the SDK sends. A test never calls a subroutine of another package
whose name starts with an underscore (`xt/author/private-subs.t` checks
`lib/`, `t/` and `t/lib/`). Where nothing outside shows a behaviour, the
module offers a small seam for tests instead, documented under *FOR TESTS*
in its POD, or takes what the test replaces as a constructor argument.

Module state (file-scope variables that code assigns to) belongs to the
registry of `Sentry::Internal::Process`: a per-process value, or reset by a
reset registered there (`xt/author/module-state.t` checks it). Tests start
from a fresh program with `Sentry::Internal::Process->reset_for_tests`,
never by resetting single modules.

Code whose lines or source a test asserts (what dies, warns, croaks at its
caller or captures, the calls a span's code location names, and the frames
and source lines around them) lives in a fixture file under
`t/lib/Fixture/`: modules `Fixture::<Topic>`, scripts, templates and other
files below `t/lib/Fixture/<Topic>/`. A test about the main program runs a
fixture script as one. Tests assert the fixture's lines and source
literally; whoever changes a fixture adjusts the tests asserting it.
Fixtures keep their layout (`.perlierignore` lists them), so adding a
line to a test or reformatting it shifts nothing asserted. Tests do not
measure lines with `__LINE__` (`xt/author/line-numbers.t`).

What a test gives the SDK uses the SDK's constants and enums, so that a
renamed or misspelled value fails at compile time:

```perl
Sentry::SDK->capture_message('Disk full', Sentry::Severity::WARNING);
Sentry::Envelope::Item->for_batch(Sentry::Internal::ItemType::LOG, \@logs);
```

What a test expects the SDK to send stays a literal, as it is on the wire:
an assertion made of the constants it checks would pass whatever their
values.

```perl
is_deeply $transport->client_reports->discarded_events,
  [{ reason => 'before_send', category => 'error', quantity => 1 }];
```

Tests of how the SDK reads strings (e.g. a level given as `'warning'`, a
value of an environment variable) give strings, as users do.

## Performance

A pull request may make no case of [`xt/bench`](../xt/bench) more than
1 % more expensive than the master it branched from. The *Performance*
workflow counts the instructions per operation of both and fails above
that, and above 3 % over the latest release; a commit accepts a cost on
purpose with a `Performance-accepted:` trailer;
`xt/bench/instructions-docker master HEAD` counts them locally
(see [Counting instructions](../xt/bench/README.md#counting-instructions)).

## Releasing

Releases are made from `master`, normally by running the **CPAN release**
workflow (Actions, *Run workflow*) with the version and, for a developer
release, *TRIAL*. After the CI passes and a reviewer of the `cpan` environment
approves, it runs `.github/ci/minil-release`, which uploads to CPAN and pushes
the release commit and an annotated tag. The tag push creates the GitHub
release with the Changes section as notes.

Before that, list every user-visible change under `{{$NEXT}}` in `Changes`;
the release stops if that section is empty.

Check the cost against the previous release, PREVIOUS below, which the
Performance job does only until a commit accepts a cost:

```sh
xt/bench/instructions-docker --budget 3 PREVIOUS master
```

For wall-clock time, run `xt/bench/run.pl` on one quiet machine as is and
with `BENCH_SDK_LIB` set to the previous release's `lib/` (e.g. from
`git archive`), and compare.

If the workflow is unavailable, release locally from a clean, current checkout
of `master`, with `~/.pause` and the develop dependencies
(`.github/ci/install-deps develop`):

```sh
PATH=$PWD/local/bin:$PATH PERL5LIB=$PWD/local/lib/perl5 \
  .github/ci/minil-release X.Y.Z [--trial]
```

Never run `minil release`: it tags without an annotation, does not mark TRIAL
releases in `Changes` (so GitHub would not mark them as prereleases), and dates
the `Changes` entry by the last commit instead of the release.

Minilla's spelling and PAUSE-permission release tests are skipped on purpose:
their modules are not development dependencies in `cpanfile`.

## Payload schemas

What the SDK sends is checked against JSON Schemas, and the types of its
fields come from them. `schema/` holds, at the versions of
`schema/versions.json`:

- `typescript/sentry-core.schema.json`: the TypeScript types of
  `@sentry/core` that `typescript/entry.ts` names, converted by
  `ts-json-schema-generator` (in Docker, `generate-typescript`).
- `supplement.json`: what those types cannot say or say for JavaScript
  only: integers (TypeScript knows only `number`), and where Relay takes
  more or other than `@sentry/core` describes. Each patch names the file
  and line of Relay at the pinned tag that says so; `check-relay.pl`
  verifies them.
- `conventions/attribute-types.json`: the attribute types of
  `sentry-conventions`.

`generate-perl.pl` writes `xt/conformance/lib/Local/PayloadFields.pm` from
the schemas with the supplement applied: the type of each field of each
payload, by which the conformance tests check integers. Nothing of it is
needed at run time or shipped: the SDK takes values as the type Sentry
expects where they enter it.

To update, bump the versions in `schema/versions.json`, run
`make -C schema` (Docker and git), fix what `check-relay.pl` reports in
`supplement.json`, and review the diff of `schema/` and of `PayloadFields.pm`.

`xt/conformance` (CI job *Payload conformance*) validates the envelopes the
SDK sends, made from numbers read from text and text used as numbers,
against the schemas with `JSON::Schema::Modern`, holds integers to Relay's
stricter rule (`42.0` is none), checks attribute types against
`sentry-conventions`, and fails if `PayloadFields.pm` is not what `schema/`
generates:

```sh
prove -lr xt/conformance
```
