use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Client::Buffer::Batch;
use Sentry::Internal::Client::Buffer::Spans;

describe 'Sentry::Internal::Client::Buffer' => sub {
  my $buffer;

  before each => sub {
    $buffer = Sentry::Internal::Client::Buffer::Batch->new(
      item_type => 'log',
      max_items => 3,
      interval  => 5
    );
  };

  # The payloads of the items taken
  my $taken = sub () {
    return [map { [$_->type, $_->payload] } $buffer->take_items];
  };

  it 'is due when full or when its oldest item waited long enough' => sub {
    my @due  = map { $buffer->add($_->[0], $_->[1]) } [a => 100], [b => 101];
    my @full = ($buffer->add(c => 102), $taken->(), $taken->());
    my @old  = map { $buffer->add($_->[0], $_->[1]) } [d => 200], [e => 205];

    is_deeply [\@due, \@full, \@old],
      [
        [!!0, !!0],
        [!!1, [[log => { version => 2, items => [qw(a b c)] }]], []],
        [!!0, !!1]
      ];
  };

  it 'has no limit without max_items' => sub {
    $buffer->max_items(undef);
    my @due = map { $buffer->add($_, 100) } 1 .. 1000;

    is_deeply [(grep {$_} @due), $buffer->is_due(105)], [!!1];
  };

  it 'is empty in a forked child' => sub {
    $buffer->add('a');
    my $child = fork // die "fork: $!";
    if (!$child) {
      require POSIX;
      POSIX::_exit($buffer->take_items ? 1 : 0);
    }
    waitpid $child, 0;

    is_deeply [$? >> 8, $taken->()],
      [0, [[log => { version => 2, items => ['a'] }]]];
  };
};

describe 'Sentry::Internal::Client::Buffer::Spans' => sub {
  it 'needs the dynamic sampling context of the traces it sends' => sub {
    is_deeply [
      map {
        my @args = @$_;
        eval { Sentry::Internal::Client::Buffer::Spans->new(@args); 1 }
          ? undef
          : $@
      } [],
      [sampling_context_of => sub ($root) { {} }]
      ],
      [
        "Sentry::Internal::Client::Buffer::Spans needs sampling_context_of\n",
        undef
      ];
  };
};

runtests;
