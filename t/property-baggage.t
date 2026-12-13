use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(for_all same);
use Sentry::Internal::Tracing::Baggage qw(sentry_entries with_sentry_entries);

# The baggage header carries the sampling context to the next service and
# back: see the examples in sentry-tracing-baggage.t

use constant TOKEN => [[0x61, 0x7a], [0x30, 0x39]];

# A sampling context as the SDK makes it: names of letters and "_", values
# any text
sub sampling_context($random) {
  return {
    map {
      (
        $random->string([[0x61, 0x7a], [0x5f, 0x5f]], 10) ||
          'a' => $random->text,
      )
    } 1 .. $random->below(6),
  };
}

# A header of other vendors, with properties and spaces
sub others($random) {
  return join ',',
    map {
      my $member =
        'x' . $random->string(TOKEN, 6) . '=' . $random->string(TOKEN);
      ($random->pick('', ' ')) .
        $member .
        ($random->chance(0.3) ? ';p=' . $random->string(TOKEN) : '') .
        $random->pick('', ' ');
    } 1 .. $random->below(4);
}

# Text as it comes back: characters
sub as_characters($context) {
  my %characters = %$context;
  utf8::upgrade($_) for values %characters;
  return \%characters;
}

describe 'Sentry::Internal::Tracing::Baggage' => sub {
  it 'reads back the sampling context it writes' => sub {
    for_all 'round trip',
      sub ($random) { (others($random), sampling_context($random)) },
      sub ($others, $context) {
        same sentry_entries(with_sentry_entries($others, $context)),
          as_characters($context);
      };
  };

  it 'keeps the members of other vendors as they are' => sub {
    for_all 'others kept',
      sub ($random) { (others($random), sampling_context($random)) },
      sub ($others, $context) {
        my @members = grep { length }
          map { s/\A\s+|\s+\z//gr }
          split /,/, $others;
        my @kept = grep { !/\Asentry-/ } split /,/,
          with_sentry_entries($others, $context);
        same \@kept, \@members;
      };
  };

  # https://www.w3.org/TR/baggage/#limits: a full header from upstream
  it 'keeps the entries of Sentry within the limits of a full header' => sub {
    for_all 'within limits',
      sub ($random) {
        my $others = join ',',
          map {
            'x' . $random->string(TOKEN, 6) . '=' . $random->string(TOKEN)
          } 1 .. $random->between(1, 400);
        ($others, sampling_context($random));
      },
      sub ($others, $context) {
        my $header = with_sentry_entries($others, $context);
        my $members = () = split /,/, $header;
        same
          [sentry_entries($header), $members <= 180, length($header) <= 8192],
          [as_characters($context), !!1, !!1];
      };
  };

  it 'reads any header without dying, at most 180 entries' => sub {
    for_all 'garbage',
      sub ($random) {
        $random->chance(0.2)
          ? join(',', map { "sentry-m$_=$_" } 1 .. $random->between(170, 200))
          : join '',
            $random->list(
              sub ($r) {
                $r->one_of(
                  sub ($r) { $r->text },
                  sub ($r) {
                    $r->pick('sentry-', '=', ',', ';', '%', '%2', ' ');
                  },
                );
              },
              200,
            );
      },
      sub ($header) { keys sentry_entries($header)->%* <= 180 };
  };
};

runtests;
