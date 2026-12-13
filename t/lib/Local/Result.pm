package Local::Result;
use Sentry::Internal::Base;

use B ();
use Exporter qw(import);
use Scalar::Util qw(blessed);
use Test::More ();

our @EXPORT_OK = qw(is_result);

# is_deeply compares a Sentry::Result by its string, which shows the
# references it holds by address: two results holding equal hashes would
# differ. is_result compares what results hold, at any depth (in lists,
# hashes and other results), and shows both sides as a whole:
#
#   Structures begin differing at:
#        $got->[0][2] = 'no host'
#   $expected->[0][2] = 'no project id'
#   got:      [fail("no host")]
#   expected: [fail("no project id")]
sub is_result($got, $expected, $name = undef) {
  local $Test::Builder::Level = $Test::Builder::Level + 1;
  return !!1 if Test::More::is_deeply(_held($got), _held($expected), $name);
  Test::More::diag(
    'got:      ' . _shown($got) . "\n" . 'expected: ' . _shown($expected),
  );
  return !!0;
}

# Marks what was a result: is_deeply compares code by identity, so no
# plain value (e.g. ['ok', 1]) passes for one
my $Result = sub {};

sub _held($thing) {
  return [map { _held($_) } $thing->@*] if ref $thing eq 'ARRAY';
  return { map { ($_ => _held($thing->{$_})) } keys $thing->%* }
    if ref $thing eq 'HASH';
  return $thing if !_is_result($thing);
  return $thing->is_ok
    ? [$Result, 'ok', _held($thing->value)]
    : [$Result, 'fail', $thing->reason, _held($thing->detail)];
}

sub _shown($thing) {
  return 'undef' if !defined $thing;
  return '[' . join(', ', map { _shown($_) } $thing->@*) . ']'
    if ref $thing eq 'ARRAY';
  return (
    '{' .
    join(
      ', ',
      map { "$_ => @{[ _shown($thing->{$_}) ]}" } sort keys $thing->%*,
    ) .
    '}'
  ) if ref $thing eq 'HASH';
  return ref $thing ? overload::StrVal($thing) : B::perlstring($thing)
    if !_is_result($thing);
  return 'ok(' . _shown($thing->value) . ')' if $thing->is_ok;
  return (
    'fail(' .
    join(
      ', ',
      map { _shown($_) }
        $thing->reason,
        defined $thing->detail ? $thing->detail : (),
    ) .
    ')'
  );
}

sub _is_result($thing) {
  return blessed $thing && $thing->isa('Sentry::Result');
}

1;
