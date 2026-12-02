use Mojo::Base -strict, -signatures;

use Mojo::Util 'dumper';
use Test::More;
use Sentry::Util qw(
  uuid4 truncate merge
);

subtest 'uuid4()' => sub {
  ok(uuid4() =~ m{\A [a-z0-9]{32} \z}xms);
};

subtest 'truncate()' => sub {
  is(truncate('abcdef', 2), 'ab...');
};

subtest 'merge()' => sub {
  my %target = (a => 'a');
  my %source = (b => {}, c => {});
  merge(\%target, \%source, 'b');
  is_deeply(\%target, { a => 'a', b => {} });
};

done_testing;
