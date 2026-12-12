use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::ApiAttribute qw(parse_environment parse_release);
use Local::Result                  qw(is_result);
use Sentry::Internal::JSON         qw(encode_json);
use Sentry::Result;

use constant {
  TOO_LONG        => Sentry::Internal::ApiAttribute::TOO_LONG,
  RESTRICTED_NAME => Sentry::Internal::ApiAttribute::RESTRICTED_NAME,
  BAD_CHARACTERS  => Sentry::Internal::ApiAttribute::BAD_CHARACTERS,
};

# The results of $parse for the names, by their reasons (undef: taken)
sub results_of ($parse, %reason) {
  my @names = sort keys %reason;
  return [
    [map { $parse->($_) } @names],
    [
      map {
        defined $reason{$_}
          ? Sentry::Result->fail($reason{$_})
          : Sentry::Result->ok($_)
      } @names
    ]
  ];
}

describe 'Sentry::Internal::ApiAttribute' => sub {
  it 'parse_release() takes what Sentry takes, telling why not' => sub {
    is_result @{
      results_of(
        \&parse_release,
        'my-app@1.0.0'      => undef,
        'v 1'               => undef,
        ' '                 => undef,
        '...'               => undef,
        'x' x 200           => undef,
        "\x{20ac}" x 66     => undef,
        'x' x 201           => TOO_LONG,
        "\x{20ac}" x 67     => TOO_LONG,
        "\xe2\x82\xac" x 67 => TOO_LONG,
        "\xe4" x 100        => undef,
        "\xe4" x 101        => TOO_LONG,
        '.'                 => RESTRICTED_NAME,
        '..'                => RESTRICTED_NAME,
        'Latest'            => RESTRICTED_NAME,
        'deploy/2'          => BAD_CHARACTERS,
        'deploy\\2'         => BAD_CHARACTERS,
        "1\n2"              => BAD_CHARACTERS,
        "1\r2"              => BAD_CHARACTERS,
        "1\t2"              => BAD_CHARACTERS,
        "1\x0c2"            => BAD_CHARACTERS,
        "1\x7f2"            => BAD_CHARACTERS,
      )
    };
  };

  it 'parse_environment() takes what Sentry takes, telling why not' => sub {
    is_result @{
      results_of(
        \&parse_environment,
        'production' => undef,
        'my env'     => undef,
        'x' x 64     => undef,
        ''           => undef,
        'x' x 65     => TOO_LONG,
        'None'       => RESTRICTED_NAME,
        'none'       => RESTRICTED_NAME,
        '..'         => RESTRICTED_NAME,
        'eu/west'    => BAD_CHARACTERS,
        "prod\n"     => BAD_CHARACTERS,
      )
    };
  };

  # The JSON codecs write text perl also holds as number as number, and
  # Sentry drops sessions whose release is no string
  it 'gives names of digits as text, also numbers and text used as one' =>
    sub {
      my $used_as_number = '2';
      my $unused         = $used_as_number +0;
      is encode_json([
        map { $_->($used_as_number)->value, $_->(7)->value } \&parse_release,
        \&parse_environment
      ]),
      '["2","7","2","7"]';
    };
};

runtests;
