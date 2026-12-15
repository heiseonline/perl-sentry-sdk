package Sentry::Internal::Tracing::SpanSize;
use Sentry::Internal::Base;

use bytes ();
use Exporter qw(import);
use List::Util qw(sum0);
use Sentry::Internal::Text qw(truncate);

our @EXPORT_OK = qw(estimated_bytes fitted);

# The size of spans as sent, and keeping each below the limit of a span
# item: 1 MiB (https://develop.sentry.dev/sdk/foundations/envelopes/#size-limits).
# Relay rejects an envelope with a span beyond it whole, all spans of the
# trace in it (too_large:span). Below by a margin, for what the estimate
# leaves out (the envelope's item header, a segment name changed later).
use constant MAX_BYTES => 1_000_000;

use constant {
  # Bytes estimated of a span and of each attribute besides key and value
  _SPAN_BYTES => 210,
  _ATTRIBUTE_BYTES => 32,
  _LINK_BYTES => 80, # trace and span id
  _ELEMENT_BYTES => 3, # quotes and comma

  # What is left of a string cut to fit, at least
  _MIN_STRING_BYTES => 1024,

  # Of cutting strings: each round fits closer
  _CUT_ROUNDS => 3,

  # Bytes a control character takes beyond its own as \u00XX
  _CONTROL_ESCAPE_BYTES => 5,
};

# $payload: a span as sent (typed attributes). Quick: its text (name,
# keys and values) joined and sized at once, without encoding it. That is
# the sum of the parts: bytes beyond ASCII count 2 each, as Latin-1 or
# upgraded to UTF-8 by the join.
sub estimated_bytes($payload) {
  my @links = ($payload->{links} // [])->@*;
  my $bytes = _SPAN_BYTES + _LINK_BYTES * @links;

  # Copies: stringifying a number would make it a string to JSON encoders
  my @texts = ($payload->{name});
  for my $attributes (
    grep { ref eq 'HASH' }
      $payload->{attributes},
      map { $_->{attributes} } @links,
  ) {
    $bytes += _ATTRIBUTE_BYTES * keys $attributes->%*;
    for my $key (keys $attributes->%*) {
      my $value = $attributes->{$key}{value};
      if (ref $value eq 'ARRAY') {
        $bytes += _ELEMENT_BYTES * @$value;
        push @texts, $key, @$value;
      } else {
        push @texts, $key, $value;
      }
    }
  }
  return $bytes + _text_bytes(join '', grep { defined } @texts);
}

# $payload cut to fit into MAX_BYTES, and its estimated bytes. Like Relay
# trims spans: the largest strings of its attributes are cut to the same
# length, not below _MIN_STRING_BYTES; if that is not enough, the largest
# lists go. A new hash then, $payload stays as it is. Name and links are
# not cut: a span still too big then is sent as it is.
sub fitted($payload) {
  my $bytes = estimated_bytes($payload);
  return ($payload, $bytes) if $bytes <= MAX_BYTES;

  my %attributes = ($payload->{attributes} // {})->%*;
  my %value_bytes =
    map { ($_ => _value_bytes($attributes{$_}{value})) } keys %attributes;
  my @strings = grep { $attributes{$_}{type} eq 'string' } keys %attributes;
  my $over = $bytes - MAX_BYTES;

  # Cut by characters: the estimate of the cut strings decides whether
  # another round is needed, as characters take 1 to 6 bytes
  for (1 .. _CUT_ROUNDS) {
    my $level = _level($over, [@value_bytes{@strings}]) // last;
    for my $key (grep { $value_bytes{$_} > $level } @strings) {
      my $value = $attributes{$key}{value};
      my $chars = int(length($value) * $level / $value_bytes{$key});
      $attributes{$key} = {
        $attributes{$key}->%*,
        value => truncate($value, $chars),
      };
      $over -= $value_bytes{$key};
      $value_bytes{$key} = _value_bytes($attributes{$key}{value});
      $over += $value_bytes{$key};
    }
    last if $over <= 0;
  }

  my @lists = sort { $value_bytes{$b} <=> $value_bytes{$a} || $a cmp $b }
    grep { ref $attributes{$_}{value} eq 'ARRAY' }
    keys %attributes;
  while ($over > 0 && @lists) {
    my $key = shift @lists;
    delete $attributes{$key};
    $over -= $value_bytes{$key} + _ATTRIBUTE_BYTES + _text_bytes($key);
  }

  return ({ $payload->%*, attributes => \%attributes }, MAX_BYTES + $over);
}

# The length (bytes) the largest strings are cut to so that $over bytes
# go: _MIN_STRING_BYTES if that is not enough, undef if none is longer
sub _level($over, $sizes) {
  my @sizes = sort { $b <=> $a } grep { $_ > _MIN_STRING_BYTES } $sizes->@*;
  return undef if !@sizes;
  my $cut = 0;
  for my $index (0 .. $#sizes) {
    my $next = $index < $#sizes ? $sizes[$index + 1] : _MIN_STRING_BYTES;
    my $count = $index + 1;

    # Cutting the $count largest down to $next
    my $more = ($sizes[$index] - $next) * $count;
    if ($cut + $more >= $over) {
      return int($sizes[$index] - ($over - $cut) / $count);
    }
    $cut += $more;
  }
  return _MIN_STRING_BYTES;
}

sub _value_bytes($value) {
  return _text_bytes($value) if ref $value ne 'ARRAY';
  return sum0 map { _ELEMENT_BYTES + _text_bytes($_) } $value->@*;
}

# In JSON: UTF-8, quotes, backslashes and control characters escaped.
# Strings without UTF-8 flag count 2 bytes each beyond ASCII: exact for
# Latin-1, more than UTF-8 encoded text takes.
sub _text_bytes($text) {
  return 0 if !defined $text;
  my $bytes = utf8::is_utf8($text)
    ? bytes::length($text)
    : length($text) + ($text =~ tr/\x80-\xff//);
  return (
    $bytes +
    ($text =~ tr/"\\\x08\x0c\n\r\t//) +
    _CONTROL_ESCAPE_BYTES * ($text =~ tr/\x00-\x07\x0b\x0e-\x1f//)
  );
}

1;

=encoding utf8

=head1 NAME

Sentry::Internal::Tracing::SpanSize - Internal: the size of spans as sent

=head1 DESCRIPTION

Internal; not part of the public API, may change without notice.
C<estimated_bytes($payload)> estimates the bytes of a span as JSON,
C<fitted($payload)> returns it cut to fit into C<MAX_BYTES> (a margin
below 1 MiB, the limit of a span item) as far as its attributes allow,
with its estimated bytes: the largest strings of its attributes are cut
to the same length, and the largest lists dropped if that is not enough.

=cut
