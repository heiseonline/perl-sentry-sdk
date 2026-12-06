use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::JSON        qw(encode_json);
use Sentry::Internal::StatusCodes ();
use Scalar::Util                  qw(weaken);

# The rejected values are in t/options.t, by the options taking them
describe 'Sentry::Internal::StatusCodes' => sub {
  it 'contains its codes and the codes of its ranges, bounds included' =>
    sub {
      my $codes = Sentry::Internal::StatusCodes->parse([404, [500, 502]]);
      is_deeply [map { $codes->contains($_) } 403,
        404, 405, 499, 500, 501, 502, 503],
      [!!0, !!1, !!0, !!0, !!1, !!1, !!1, !!0];
    };

  it 'contains nothing if empty' => sub {
    ok !Sentry::Internal::StatusCodes->parse([])->contains(404);
  };

  # Numbers in JSON too: is_deeply would take "404" for 404
  it 'parses codes given as strings into numbers' => sub {
    is encode_json(
      Sentry::Internal::StatusCodes->parse(['404', ['500', '599']])->codes),
      '[404,[500,599]]';
  };

  it 'dies with the reason if a value is no list of codes' => sub {
    is dies { Sentry::Internal::StatusCodes->parse([[599, 500]]) },
      "not a list of HTTP status codes and ranges [from, to]\n";
  };

  it 'forgets the set of a list no longer used' => sub {
    my $list = [404];
    Sentry::Internal::StatusCodes->of($list);
    my $weak = $list;
    weaken $weak;
    undef $list;
    ok !defined $weak;
  };

  it 'is the same set for the same list' => sub {
    my $list = [404];
    my $set  = Sentry::Internal::StatusCodes->of($list);
    is_deeply [
      Sentry::Internal::StatusCodes->of($list) == $set,
      Sentry::Internal::StatusCodes->of([404]) == $set,
      ],
      [!!1, !!0];
  };
};

runtests;
