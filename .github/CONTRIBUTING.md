# Contributing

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

Code whose lines or source a test asserts (what dies, warns or captures,
and the frames and source lines around it) lives in a fixture file under
`t/lib/Fixture/` (`Fixture::<Topic>`, templates and other files below
`t/lib/Fixture/<Topic>/`). Tests assert its lines and source literally;
whoever changes a fixture adjusts the tests asserting it. Fixtures keep
their layout (`xt/author/tidy.t` skips them), so adding a line to a test
or reformatting it shifts nothing asserted.

Only where the test file itself is the subject, e.g. the place of its own
call that a croak or a span's code location names, the code stays in the
test, with `__LINE__` on the same line as the call: in its statement, or
just before it in a one-line block. Keep that line short enough that
`perltidy` leaves it whole: which line Perl reports for a statement it
breaks depends on the code in it.

```perl
my $line = __LINE__, $client->capture_message('hello');
my ($line, $error) = (__LINE__, eval { $ftp->cwd(1, 2); 1 } ? undef : $@);
eval { $line = __LINE__; $dbh->do('SELECT * FROM nope') };
```

A line counted from another (`__LINE__ + 1`) breaks on the next line added
in between; `xt/author/line-numbers.t` forbids it.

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

## Releasing

Releases are made from `master`, normally by running the **CPAN release**
workflow (Actions, *Run workflow*) with the version and, for a developer
release, *TRIAL*. After the CI passes and a reviewer of the `cpan` environment
approves, it runs `.github/ci/minil-release`, which uploads to CPAN and pushes
the release commit and an annotated tag. The tag push creates the GitHub
release with the Changes section as notes.

Before that, list every user-visible change under `{{$NEXT}}` in `Changes`;
the release stops if that section is empty.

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
