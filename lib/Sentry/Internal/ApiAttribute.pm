package Sentry::Internal::ApiAttribute;
use Sentry::Internal::Base;

use Exporter       qw(import);
use Sentry::Result ();

our @EXPORT_OK = qw(parse_environment parse_release);

# What Sentry takes as release and environment: its validate_release and
# validate_environment (https://github.com/getsentry/sentry-release-parser),
# which ingestion applies. Values failing them are stripped from events.
# Taken as text: the JSON codecs would write digits perl also holds as
# number as number, and Sentry drops sessions whose release is no string.
use constant {
  BAD_CHARACTERS  => 'contains a control character, slash or backslash',
  RESTRICTED_NAME => 'a name Sentry reserves',
  TOO_LONG        => 'too long',
};

use constant _BAD_CHARACTERS        => qr{[\\/\x00-\x1f\x7f]};
use constant _MAX_RELEASE_BYTES     => 200;
use constant _MAX_ENVIRONMENT_BYTES => 64;

sub parse_release ($name) {
  return _parsed($name, _MAX_RELEASE_BYTES, qr/\A(?:\.|\.\.|latest)\z/i);
}

sub parse_environment ($name) {
  return _parsed($name, _MAX_ENVIRONMENT_BYTES, qr/\A(?:\.|\.\.|none)\z/i);
}

sub _parsed ($name, $max_bytes, $restricted) {
  return
      _bytes($name) > $max_bytes ? Sentry::Result->fail(TOO_LONG)
    : $name =~ $restricted       ? Sentry::Result->fail(RESTRICTED_NAME)
    : $name =~ _BAD_CHARACTERS   ? Sentry::Result->fail(BAD_CHARACTERS)
    :                              Sentry::Result->ok("$name");
}

# Sentry counts the bytes of UTF-8. Byte strings are sent as
# Sentry::Internal::JSON does: UTF-8 if valid, else Latin-1.
sub _bytes ($string) {
  my $copy = $string;
  utf8::decode($copy) if !utf8::is_utf8($copy);
  utf8::encode($copy);
  return length $copy;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::ApiAttribute - Internal: releases and environments Sentry takes

=head1 SYNOPSIS

  use Sentry::Internal::ApiAttribute qw(parse_release);

  my $release = parse_release($name)->value_or(sub ($reason, $) {...});

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.

=head1 FUNCTIONS

=head2 parse_release, parse_environment

A L<Sentry::Result>: the name, or why Sentry would strip it from
events, one of the constants C<TOO_LONG> (more than 200 or 64 bytes of
UTF-8), C<RESTRICTED_NAME> (C<.>, C<..>, and C<latest> or C<None> in any
case) and C<BAD_CHARACTERS> (control characters, C</>, C<\>).

=cut
