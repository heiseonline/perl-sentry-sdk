# Contributing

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
