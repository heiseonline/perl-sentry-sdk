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
