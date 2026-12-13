use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use File::Temp qw(tempfile);
use Test::More;

# The release tooling is not part of the distribution
my $script = '.github/ci/release-notes';
plan skip_all => 'release tooling is checked in a git checkout only'
  unless -e $script;

sub notes(@args) {
  my ($fh, $changes) = tempfile;
  print {$fh} <<'CHANGES';
Revision history for Perl extension Sentry-SDK

{{$NEXT}}

  Upgrading: read
  https://example.com/MIGRATION.md

  Incompatible changes

    Sending

    - Envelopes go to /api/<project>/envelope/, see `send_envelope` and
      http_timeout.
    - Sentry::Hub is removed:
        Sentry::Hub->init      -> Sentry::SDK->init
        $hub->run($cb)         -> call the code directly
      Wrappers get ($integration, $orig, @args), not `system { $p } @args`.

1.3.9  2024-11-21 08:47:30 CET

  - Improved test stability (#29)
CHANGES
  close $fh;
  open my $notes, '-|', $^X, $script, @args, $changes or die $!;
  my $output = do {
    local $/;
    <$notes>;
  };
  close $notes;
  return ($output, $? >> 8);
}

is_deeply [notes('{{$NEXT}}')], [<<'MARKDOWN', 0], 'is Markdown';
Upgrading: read https://example.com/MIGRATION.md

## Incompatible changes

### Sending

- Envelopes go to /api/\<project\>/envelope/, see `send_envelope` and http\_timeout.
- Sentry::Hub is removed:

  ```
  Sentry::Hub->init      -> Sentry::SDK->init
  $hub->run($cb)         -> call the code directly
  ```
  Wrappers get ($integration, $orig, `@args`), not `system { $p } @args`.
MARKDOWN

is_deeply [notes('1.3.9')],
  ["- Improved test stability (#29)\n", 0],
  'keeps references to issues';
is_deeply [notes('2.0.0')], ['', 1], 'fails for a missing version';
is_deeply [notes('--trial', '1.3.9')], ['', 1], 'tells a release is no trial';

done_testing;
