use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Property qw(for_all same);
use Sentry::DSN;
use Sentry::Internal::URL ();

# URLs and DSNs are read as written and written as read: see the examples
# in url.t and dsn.t

use constant {
  TOKEN => [[0x61, 0x7a], [0x30, 0x39]],
  HEX => [[0x61, 0x66], [0x30, 0x39]],
};

describe 'Sentry::Internal::URL' => sub {
  it 'writes any string it parsed as it was' => sub {
    for_all 'round trip',
      sub ($random) {
        join '',
          $random->list(
            sub ($r) {
              $r->one_of(
                sub ($r) { $r->string(TOKEN, 4) },
                sub ($r) { $r->pick(split ' ', ': / // ? # @ [ ] & = % . -') },
                sub ($r) { $r->text(3) },
              );
            },
            12,
          );
      },
      sub ($string) {
        my $parsed = Sentry::Internal::URL->parse($string);

        # An empty port is no port
        return 1
          if defined $parsed->host && $string =~ m{//[^/?#]*:(?:[/?#]|\z)};
        same $parsed->to_string, $string;
      };
  };
};

describe 'Sentry::DSN' => sub {
  my $dsn = sub ($random) {
    my %parts = (
      protocol => $random->pick('http', 'https'),
      user => $random->string(HEX, 32) || 'k',
      pass => $random->chance(0.3) ? $random->string(HEX, 32) : undef,
      host => $random->pick(
        'sentry.example.com',
        'o1.ingest.example',
        '127.0.0.1',
        '[::1]',
      ),
      port => $random->chance(0.5) ? $random->between(1, 65535) : undef,
      path => join(
        '',
        map { '/' . ($random->string(TOKEN, 5) || 'p') } 1 .. $random->below(3),
      ),
      project_id => $random->between(1, 999999),
    );
    my $userinfo = $parts{user} . (defined $parts{pass} ? ":$parts{pass}" : '');
    my $port = defined $parts{port} ? ":$parts{port}" : '';
    (
      "$parts{protocol}://$userinfo\@$parts{host}$port$parts{path}/$parts{project_id}",
      \%parts,
    );
  };

  it 'reads the parts of any DSN' => sub {
    for_all 'parts', $dsn, sub ($string, $parts) {
      my $parsed = Sentry::DSN->parse($string)->value;
      same { map { ($_ => $parsed->$_) } keys %$parts }, $parts;
    };
  };

  it 'reads back what it writes, without the secret key in public' => sub {
    for_all 'round trip', $dsn, sub ($string, $parts) {
      my $parsed = Sentry::DSN->parse($string)->value;
      my $public = Sentry::DSN->parse($parsed->to_public_string)->value;
      same [$parsed->to_string, $public->pass, $public->user],
        [$string, undef, $parts->{user}];
    };
  };
};

runtests;
