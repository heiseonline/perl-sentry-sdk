use Mojo::Base -strict, -signatures;

use Mojo::Util 'dumper';
use Test::More;
use Sentry::Util qw(
  uuid4 truncate merge random random_hex
);

subtest 'uuid4()' => sub {
  ok(uuid4() =~ m{\A [a-z0-9]{32} \z}xms);
};

subtest 'random_hex()' => sub {
  my @ids = map { random_hex(16) } 1 .. 2;

  is_deeply [map { /\A[0-9a-f]{16}\z/ ? 1 : 0 } @ids], [1, 1];
  isnt $ids[0], $ids[1];
};

sub in_child ($cb) {
  pipe my $reader, my $writer or die $!;
  my $pid = fork // die $!;
  if (!$pid) {
    close $reader;
    print {$writer} $cb->();
    close $writer;
    require POSIX;
    POSIX::_exit(0);
  }
  close $writer;
  my $result = <$reader>;
  waitpid $pid, 0;
  return $result;
}

subtest 'random() and random_hex() differ between forked processes' => sub {
  random();
  my @child = split / /, in_child(sub { join ' ', random(), random_hex(32) });

  isnt $child[0], random();
  isnt $child[1], random_hex(32);
};

subtest 'random() keeps an srand() of the application' => sub {
  my $lib  = $INC{'Sentry/Util.pm'} =~ s{/Sentry/Util\.pm\z}{}r;
  my $code = q{
    srand 42;
    my $expected = rand;
    srand 42;
    print random() == $expected ? 'kept' : 'reseeded';
  };

  # A fresh process: random() has not been called there yet
  open my $perl, '-|', $^X, "-I$lib", '-MSentry::Util=random', '-e', $code
    or die $!;

  is do { local $/; <$perl> }, 'kept';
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
