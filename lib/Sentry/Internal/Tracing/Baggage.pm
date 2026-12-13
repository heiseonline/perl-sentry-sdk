package Sentry::Internal::Tracing::Baggage;
use Sentry::Internal::Base;

use Exporter               qw(import);
use Sentry::Internal::Text qw(trim);

our @EXPORT_OK = qw(sentry_entries with_sentry_entries);

# https://www.w3.org/TR/baggage/ carries the dynamic sampling context as
# entries prefixed with "sentry-"
use constant _PREFIX => 'sentry-';

# https://www.w3.org/TR/baggage/#limits: members beyond them are dropped
use constant _MAX_BYTES   => 8192;
use constant _MAX_MEMBERS => 180;

# The sentry- entries of a baggage header, decoded and without prefix
sub sentry_entries ($header) {
  my %entries;
  for my $member (_members($header)) {
    my ($key, $value) = _key_value($member) or next;
    next if index($key, _PREFIX) != 0;
    $entries{ substr $key, length _PREFIX } = _decode($value);
  }
  return \%entries;
}

# The baggage header for an outgoing request: the entries of other vendors
# in $header stay as they are, those of Sentry are replaced by $context.
# Within the limits the next service reads: others are kept up to the
# first that leaves no room for Sentry's, as the next service would read
# them up to the limits.
sub with_sentry_entries ($header, $context) {
  my @sentry
    = map { _PREFIX . "$_=" . _encode($context->{$_}) } sort keys $context->%*;
  my $members = @sentry;
  my $bytes   = length join ',', @sentry;
  my @others;
  for my $member (_members($header)) {
    my ($key) = _key_value($member);
    next if defined $key && index($key, _PREFIX) == 0;
    $bytes += ($members ? 1 : 0) + length $member;
    last if ++$members > _MAX_MEMBERS || $bytes > _MAX_BYTES;
    push @others, $member;
  }
  return join ',', @others, @sentry;
}

sub _members ($header) {
  $header //= '';
  if (length $header > _MAX_BYTES) {
    my $last_comma = rindex substr($header, 0, _MAX_BYTES + 1), ',';
    $header = $last_comma < 0 ? '' : substr $header, 0, $last_comma;
  }
  my @members = grep {length} map { trim($_) } split /,/, $header;
  return @members > _MAX_MEMBERS ? @members[0 .. _MAX_MEMBERS - 1] : @members;
}

# Properties (";prop") belong to the value of other vendors only. split,
# not a regex: a lazy value followed by optional spaces backtracks
# quadratically on inner spaces.
sub _key_value ($member) {
  my ($pair) = split /;/, $member, 2;
  my ($key, $value) = map { trim($_) } split /=/, $pair // '', 2;
  return if !defined $value || !length $key || $key =~ /\s/;
  return ($key, $value);
}

sub _decode ($value) {
  my $string = $value =~ s/%([0-9a-fA-F]{2})/chr hex $1/ger;
  utf8::decode($string);
  return $string;
}

# Everything but unreserved characters: values may contain commas,
# semicolons and spaces, which delimit baggage members
sub _encode ($value) {
  my $bytes = "$value";
  utf8::encode($bytes);
  return $bytes =~ s/([^A-Za-z0-9\-._~])/sprintf '%%%02X', ord $1/ger;
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::Baggage - Internal: the W3C baggage header

=head1 SYNOPSIS

  use Sentry::Internal::Tracing::Baggage qw(sentry_entries with_sentry_entries);

  my $incoming = sentry_entries('sentry-trace_id=abc,other=1');
  # { trace_id => 'abc' }

  my $outgoing = with_sentry_entries('other=1,sentry-old=x',
    { trace_id => 'abc' });
  # 'other=1,sentry-trace_id=abc'

=head1 DESCRIPTION

Internal. Reads and writes the entries of the
L<baggage header|https://www.w3.org/TR/baggage/> that carry Sentry's
dynamic sampling context.

=head1 FUNCTIONS

=head2 sentry_entries

The C<sentry->-prefixed entries of a header as hash, without the prefix and
percent-decoded.

=head2 with_sentry_entries

A header with the entries of other vendors of the given header and the
given dynamic sampling context as C<sentry->-prefixed entries.

=cut
