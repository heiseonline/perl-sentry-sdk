use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(dumped for_all same);
use Sentry::Internal::Tracing::SpanSize qw(estimated_bytes);
use Sentry::Internal::Value qw(is_number);

# Spans as sent: typed attributes of text (UTF-8 bytes, characters,
# Latin-1, control characters), numbers, lists and none, and links
sub typed_value($random) {
  return $random->one_of(
    sub ($r) { { type => 'string', value => $r->text } },
    sub ($) { { type => 'string', value => undef } },
    sub ($r) { { type => 'integer', value => $r->between(-1000, 1000) } },
    sub ($r) { { type => 'double', value => $r->between(-1000, 1000) / 8 } },
    sub ($r) {
      {
        type => 'array',
        value => [$r->list(sub ($r) { $r->chance(0.1) ? undef : $r->text })],
      }
    },
  );
}

sub typed_attributes($random) {
  return { map { ($random->text(8) => typed_value($random)) } 1 .. 5 };
}

sub span($random) {
  return {
    name => $random->text,
    attributes => typed_attributes($random),
    links => [
      map {
        $random->chance(0.2) ? {} : { attributes => typed_attributes($random) }
      } 1 .. $random->below(3),
    ],
  };
}

# Values by their flags too, which Data::Dumper does not show
sub numbers($span) {
  return [
    map {
      my $attributes = $_;
      [map { is_number($attributes->{$_}{value}) } sort keys $attributes->%*];
    } $span->{attributes}, map { $_->{attributes} // {} } $span->{links}->@*,
  ];
}

describe 'estimated_bytes()' => sub {
  # Text of mixed encodings sized together as each alone
  it 'is the sum of what the parts of a span take' => sub {
    for_all 'additive',
      sub ($random) { (span($random), typed_attributes($random)) },
      sub ($span, $attributes) {
        # Keys of their own: the same key would count once
        my %more =
          map { ("more.$_" => $attributes->{$_}) } keys $attributes->%*;
        my $empty = estimated_bytes({ name => '', attributes => {} });
        same
          estimated_bytes({
            $span->%*,
            attributes => { $span->{attributes}->%*, %more },
          }),
          estimated_bytes($span) +
            estimated_bytes({ name => '', attributes => \%more }) -
            $empty;
      };
  };

  it 'leaves the span as it was' => sub {
    for_all 'no mutation',
      sub ($random) { span($random) },
      sub ($span) {
        my $before = [dumped($span), numbers($span)];
        estimated_bytes($span);
        same [dumped($span), numbers($span)], $before;
      };
  };
};

runtests;
