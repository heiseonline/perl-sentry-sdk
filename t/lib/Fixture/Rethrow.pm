package Fixture::Rethrow;
use Sentry::Internal::Base;

# Fixture of t/stacktrace-rethrow.t: catch blocks that rethrow. The test
# asserts their lines literally; change both together.

use Sentry::Internal::Try qw(try_catch);
use Sentry::Internal::Stacktrace::Registry;
use Try::Tiny;

sub try_tiny_rethrows {
  try {
    try { die "nested\n" }
    catch { die $_ };
  } catch {
    die $_
  };
  return;
}

sub try_tiny_rethrows_in_helper {
  try { die "helped\n" }
  catch { rethrow($_) };
  return;
}

sub rethrow ($exception) { die $exception }

sub sentry_try_rethrows {
  try_catch(
    sub {
      try_catch(sub { die "nested\n" },
        sub ($error) { die $error });
    },
    sub ($error) { die $error }
  );
  return;
}

sub try_tiny_fails {
  try { die "failed\n" } catch { }
}

sub try_tiny_fails_in_catch {
  try { die "other\n" } catch { die "failed\n" };
  return;
}

# The try call has the same place in every round
sub throws_message_not_handed () {
  for my $round (1 .. 2) {
    eval {
      try { die $round == 1 ? "repeated\n" : "first\n" }
      catch {
        Sentry::Internal::Stacktrace::Registry->mark_reported($_);
        if ($round == 2) { die "repeated\n" }
      };
    };
  }
  return;
}

1;
