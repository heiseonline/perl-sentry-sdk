package Sentry::Stacktrace::Registry;
use Mojo::Base -strict, -signatures;

# Remembers the call stacks of recently thrown string exceptions. Strings
# have no identity, so a later capture_exception($@) finds its stack by
# comparing the message.
#
# A rethrow (`die $@`) passes the same message again; keeping the first stack
# preserves the place where the exception was raised. Messages without a
# trailing newline contain " at FILE line N." and are therefore unique per
# throw site anyway.

my $MAX_ENTRIES = 20;
my @Entries;

sub record ($package, $message, $frames) {
  my ($existing) = grep { $_->{message} eq $message } @Entries;
  @Entries = grep { $_ != ($existing // 0) } @Entries;

  push @Entries, $existing // { message => $message, frames => $frames };
  shift @Entries while @Entries > $MAX_ENTRIES;

  return;
}

sub frames_for ($package, $message) {
  my ($entry) = grep { $_->{message} eq $message } @Entries;
  return $entry && $entry->{frames};
}

sub clear ($package) {
  @Entries = ();
  return;
}

1;
