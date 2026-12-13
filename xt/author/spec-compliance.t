use FindBin ();
use lib "$FindBin::RealBin/../../lib";
use Sentry::Internal::Base;

use Sentry::Internal::JSON qw(decode_json);
use Test::More;

# Validates sentry-spec-compliance.json as Sentry's standard asks: with
# JSON Schema draft 2020-12 and format validation, plus the rule the schema
# cannot express. Whether the declarations are true is for the review.
#
# The schema is vendored, so that the test runs offline. Source:
# https://develop.sentry.dev/schemas/spec-compliance.json, fetched
# 2026-12-06 (spec-compliance standard 0.1.0). Update it with the standard.

eval {
  require JSON::Schema::Modern;
  1;
} or do {
  my $why = 'JSON::Schema::Modern is not installed (cpanfile, develop)';
  die "$why\n" if $ENV{CI};
  plan skip_all => $why;
};

sub slurp($path) {
  open my $fh, '<:raw', $path or die "Cannot read $path: $!\n";
  local $/;
  return scalar <$fh>;
}

my $schema = decode_json(
  slurp("$FindBin::RealBin/data/spec-compliance.schema.json"),
);
my $manifest = decode_json(
  slurp("$FindBin::RealBin/../../sentry-spec-compliance.json"),
);

my $validator = JSON::Schema::Modern->new(
  specification_version => 'draft2020-12',
  validate_formats => 1,
);
my $result = $validator->evaluate($manifest, $schema);
ok $result->valid, 'the manifest is valid against the schema' or
  diag join "\n", map { $_->stringify } $result->errors;

is $manifest->{'$schema'}, $schema->{'$id'}, 'the manifest names the schema';

for my $spec_id (sort keys(($manifest->{specs} // {})->%*)) {
  my $spec = $manifest->{specs}{$spec_id};
  my @both = grep { exists(($spec->{non_applicable} // {})->{$_}) } sort keys(
    ($spec->{sections} // {})->%*
  );
  is_deeply \@both,
    [],
    "$spec_id: no section is implemented and non-applicable";
}

done_testing;
