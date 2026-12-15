use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(dumped for_all same);
use MIME::Base64 qw(encode_base64);
use Sentry::DataScrubber ();
use Sentry::Internal::DataScrubber::Filtered qw(FILTERED);
use Sentry::Internal::URL ();

# Credentials never pass the scrubber, however they are written and wherever
# they are: see the examples in data-scrubber.t

# Words of names: of credentials, of what only looks like them, and plain
# ones
use constant WORDS => qw(
  password passwd secret token api key access auth author session sid count
  cookie domain signature sig version pass pin otp user name id client private
  data x hub keyword file pem 256 2
);

# Names of credentials, in snake case
use constant CREDENTIALS => qw(
  password api_key access_token client_secret session_id auth db_url private_key
  x_hub_signature_256 csrf_token pin
);

# A name of the words in a notation, e.g. snake or camel case
use constant NOTATIONS => (
  sub (@words) { join '_', @words },
  sub (@words) { join '-', @words },
  sub (@words) { uc join '_', @words },
  sub (@words) { join '-', map { ucfirst } @words },
  sub (@words) { join '', $words[0], map { ucfirst } @words[1 .. $#words] },
  sub (@words) { join '', map { ucfirst } @words },
  sub (@words) { '$' . join '_', @words },
);

sub in_notation($index, @words) {
  return (NOTATIONS)[$index]->(@words);
}

sub scrubber($random) {
  return Sentry::DataScrubber->new(send_default_pii => $random->chance(0.5));
}

# A secret no other text of a case contains. Of a fixed length: a shorter
# one would be part of a longer one, which the check of the scrubbed text
# finds as passed.
sub secret($random) {
  my @alphanumeric = ([0x30, 0x39], [0x41, 0x5a], [0x61, 0x7a]);
  return join '',
    'Zq9',
    (map { chr $random->between($random->pick(@alphanumeric)->@*) } 1 .. 12),
    'x7';
}

sub is_secret($value) {
  return defined $value && !ref $value && $value =~ /\AZq9[[:alnum:]]{12}x7\z/;
}

# Data of names and values, among them credentials (in any notation)
# holding secrets; also as list of names and values (named arguments)
sub data_with_secrets($random, $depth = 3) {
  my $value = sub ($r) {
    $depth > 0 && $r->chance(0.3)
      ? data_with_secrets($r, $depth - 1)
      : $r->one_of(sub ($r) { $r->text }, sub ($r) { $r->between(0, 99) });
  };
  my $as_list = $random->chance(0.2);
  my @pairs = map {
    $random->chance(0.3)
      ? (
        in_notation(
          $random->below(scalar NOTATIONS),
          split /_/, $random->pick(CREDENTIALS),
        ) => secret($random),
      )
      : (
        ($as_list ? $random->pick(WORDS) : $random->text(10)) => $value->(
          $random,
        ),
      );
  } 1 .. $random->below(6);
  return $as_list ? \@pairs : { @pairs };
}

# The squashed names of credentials, as notations write them
use constant SQUASHED_CREDENTIALS => { map { (tr/_//dr => 1) } CREDENTIALS };

sub is_credential_name($name) {
  return SQUASHED_CREDENTIALS->{lc($name =~ s/[^[:alnum:]]//gr)};
}

# The secrets in $data under the name of a credential: in hashes, and in
# lists of names and values (names at even positions, every one a name)
sub secrets_in($data) {
  my @pairs =
    ref $data eq 'HASH'
      ? %$data
      : is_named_list($data)
        ? @$data
        : ref $data eq 'ARRAY'
          ? (map { (undef, $_) } @$data)
          : return ();
  my @secrets;
  while (my ($name, $value) = splice @pairs, 0, 2) {
    push @secrets,
      is_secret($value) && defined $name && is_credential_name($name)
        ? $value
        : secrets_in($value);
  }
  return @secrets;
}

sub secret_values_in($data) {
  my $type = ref $data;
  return $type eq 'HASH'
    ? map { secret_values_in($_) } values %$data
    : $type eq 'ARRAY'
      ? map { secret_values_in($_) } @$data
      : grep { is_secret($_) } $data;
}

sub is_named_list($data) {
  return !!0 if ref $data ne 'ARRAY' || @$data % 2;
  my @names = @$data[grep { !($_ % 2) } 0 .. $#$data];
  return !grep { ref || !defined || !/\A[[:alpha:]_][\w.-]*\z/ } @names;
}

describe 'Sentry::DataScrubber' => sub {
  it 'tells credentials by their words, in any notation' => sub {
    for_all 'notation does not matter',
      sub ($random) { ([$random->list(sub ($r) { $r->pick(WORDS) }, 4)]) },
      sub ($words) {
        # Numbers in a row are one in camel case: "sid00"
        return 1 if !@$words || "@$words" =~ /[0-9] [0-9]/;
        my $scrubber = Sentry::DataScrubber->new;
        my %verdicts = map {
          my $name = in_notation($_, @$words);
          (
            $name =>
              $scrubber->event_data({ $name => 'v' })->{$name} eq FILTERED,
          );
        } 0 .. NOTATIONS - 1;
        same \%verdicts, {
          map { ($_ => (values %verdicts)[0]) } keys %verdicts,
        };
      };
  };

  it 'filters the values of credentials at any depth' => sub {
    for_all 'no secret passes',
      sub ($random) { (scrubber($random), data_with_secrets($random)) },
      sub ($scrubber, $data) {
        # Those alone under credentials: a shrunk case may have the same
        # secret elsewhere, as plain value
        my %plain;
        $plain{$_}++ for secret_values_in($data);
        $plain{$_}-- for secrets_in($data);
        my @secrets = grep { !$plain{$_} } secrets_in($data);
        my $scrubbed = dumped([
          $scrubber->data($data),
          $scrubber->event_data($data),
          $scrubber->params($data),
        ]);
        my @passed = grep { index($scrubbed, $_) >= 0 } @secrets;
        die "Secrets passed: @passed\n" if @passed;
        1;
      };
  };

  it 'changes nothing it scrubbed' => sub {
    for_all 'idempotent',
      sub ($random) { (scrubber($random), data_with_secrets($random)) },
      sub ($scrubber, $data) {
        for my $method (qw(data event_data params)) {
          my $scrubbed = $scrubber->$method($data);
          same $scrubber->$method($scrubbed), $scrubbed, $method;
        }
        1;
      };
  };

  it 'leaves the data it scrubs as it was' => sub {
    for_all 'no mutation',
      sub ($random) { (scrubber($random), data_with_secrets($random)) },
      sub ($scrubber, $data) {
        my $before = dumped($data);
        $scrubber->$_($data) for qw(data event_data params);
        same dumped($data), $before;
      };
  };

  describe 'text()' => sub {
    # Credentials in text, recognized by their form
    my @carriers = (
      sub ($secret) { "https://jane:$secret\@example.com/a" },
      sub ($secret) { "https://example.com/a?b=1&access_token=$secret" },
      sub ($secret) { "https://example.com/#/cb?state=1&id_token=$secret" },
      sub ($secret) { "Bearer $secret" },
      sub ($secret) { 'Basic ' . encode_base64("jane:$secret", '') },
      sub ($secret) { "dbi:Pg:dbname=app;host=db;password=$secret" },
      sub ($secret) {
        "-----BEGIN RSA PRIVATE KEY-----\n$secret\n" .
          '-----END RSA PRIVATE KEY-----';
      },
    );
    my $prose = sub ($random) {
      join '',
        $random->list(
          sub ($r) {
            $r->pick(
              'word',
              'the',
              ' ',
              ' ',
              "\n",
              '(',
              ')',
              '.',
              ',',
              ':',
              '"',
              q{'},
              '<',
              '>',
              '[',
              ']',
              '=',
              ';',
            );
          },
          8,
        );
    };

    # Text around them, apart from them as by a space or a bracket: glued
    # to a word ("xhttps://", "worddbi:"), they are not recognized
    my $text = sub ($random) {
      (
        scrubber($random),
        $prose->($random) . $random->pick(' ', "\n", '(', '"', q{'}, '<', '='),
        $random->below(scalar @carriers),
        secret($random),
        $random->pick(' ', "\n", ')', '"', q{'}, '>', '.', ',', ';') .
          $prose->($random),
      );
    };

    it 'lets no credential pass' => sub {
      for_all 'no secret passes',
        $text,
        sub ($scrubber, $before, $carrier, $secret, $after) {
          my $scrubbed = $scrubber->text(
            $before . $carriers[$carrier]->($secret) . $after,
          );
          die "A secret passed: $scrubbed\n" if index($scrubbed, $secret) >= 0;
          1;
        };
    };

    it 'changes nothing it scrubbed' => sub {
      for_all 'idempotent',
        $text,
        sub ($scrubber, $before, $carrier, $secret, $after) {
          my $scrubbed = $scrubber->text(
            $before . $carriers[$carrier]->($secret) . $after,
          );
          same $scrubber->text($scrubbed), $scrubbed;
        };
    };
  };

  describe 'url()' => sub {
    my $url = sub ($random) {
      my $part = sub ($r) { $r->string([[0x61, 0x7a], [0x30, 0x39]], 6) };
      my $pairs = join '&',
        map {
          $random->pick(WORDS, 'access_token') . '=' . $part->($random)
        } 1 .. $random->below(4);
      join '',
        $random->pick('https://', 'http://', '//', ''),
        $random->chance(0.5)
          ? $part->($random) . ':' . secret($random) . '@'
          : '',
        'example.com',
        $random->pick('', ':8080', ':'),
        map { '/' . $part->($random) }
          1 .. $random->below(3),
          ($random->chance(0.5) ? "?$pairs" : ''),
          ($random->chance(0.5) ? '#' . $part->($random) : '');
    };

    it 'removes user info and fragment' => sub {
      for_all 'neither',
        sub ($random) { (scrubber($random), $url->($random)) },
        sub ($scrubber, $url) {
          my $parsed = Sentry::Internal::URL->parse($scrubber->url($url));
          same [$parsed->userinfo, $parsed->fragment], [undef, undef];
        };
    };

    it 'changes nothing it scrubbed' => sub {
      for_all 'idempotent',
        sub ($random) { (scrubber($random), $url->($random)) },
        sub ($scrubber, $url) {
          my $scrubbed = $scrubber->url($url);
          same $scrubber->url($scrubbed), $scrubbed;
        };
    };
  };
};

runtests;
