use Mojo::Base -strict, -signatures;

use Mojo::Util 'dumper';
use Test::More;
use Sentry::Util qw(
  uuid4 truncate merge random_hex
);

subtest 'uuid4()' => sub {
  ok(uuid4() =~ m{\A [a-z0-9]{32} \z}xms);
};

subtest 'random_hex()' => sub {
  my @ids = map { random_hex(16) } 1 .. 2;

  is_deeply [map { /\A[0-9a-f]{16}\z/ ? 1 : 0 } @ids], [1, 1];
  isnt $ids[0], $ids[1];
};

subtest 'random_hex() differs between forked processes' => sub {
  random_hex(1);
  pipe my $reader, my $writer or die $!;
  my $pid = fork // die $!;
  if (!$pid) {
    close $reader;
    print {$writer} random_hex(32);
    close $writer;
    require POSIX;
    POSIX::_exit(0);
  }
  close $writer;
  my $child_id = <$reader>;
  waitpid $pid, 0;

  isnt $child_id, random_hex(32);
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
