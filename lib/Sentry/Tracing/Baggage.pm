package Sentry::Tracing::Baggage;
use Sentry::Base;

use Exporter qw(import);

our @EXPORT_OK = qw(sentry_entries with_sentry_entries);

# https://www.w3.org/TR/baggage/ carries the dynamic sampling context as
# entries prefixed with "sentry-"
use constant _PREFIX => 'sentry-';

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
# in $header stay as they are, those of Sentry are replaced by $context
sub with_sentry_entries ($header, $context) {
  my @members = grep {
    my ($key) = _key_value($_);
    !defined $key || index($key, _PREFIX) != 0;
  } _members($header);
  push @members,
    map { _PREFIX . "$_=" . _encode($context->{$_}) } sort keys $context->%*;
  return join ',', @members;
}

sub _members ($header) {
  return grep {length} map {s/\A\s+|\s+\z//gr} split /,/, $header // '';
}

# Properties (";prop") belong to the value of other vendors only
sub _key_value ($member) {
  my ($key, $value) = $member =~ /\A([^=\s]+)\s*=\s*([^;]*?)\s*(?:;.*)?\z/s
    or return;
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

Sentry::Tracing::Baggage - Internal: the W3C baggage header

=head1 SYNOPSIS

  use Sentry::Tracing::Baggage qw(sentry_entries with_sentry_entries);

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
