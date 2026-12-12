use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Client::Buffer::Batch;
use Sentry::Internal::Client::Buffer::Sessions;
use Sentry::Internal::Client::Buffer::Spans;
use Sentry::Internal::ReleaseHealth::Session;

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

describe 'Sentry::Internal::Client::Buffer::Sessions' => sub {
  my $buffer;
  my $start = sub () {
    Sentry::Internal::ReleaseHealth::Session->start(
      release     => '1.0',
      environment => 'production'
    );
  };
  my $taken = sub () {
    return [map { [$_->type, $_->payload->{sid}] } $buffer->take_items];
  };

  before each => sub {
    $buffer = Sentry::Internal::Client::Buffer::Sessions->new;
  };

  it 'sends what it kept apart from a dropped session' => sub {
    my ($dropped, $kept) = ($start->(), $start->());
    $buffer->add($_, 100) for $dropped, $kept;
    $buffer->drop($dropped);
    $buffer->drop($kept);
    my $emptied = $taken->();

    $buffer->add($_, 100) for $dropped, $kept;
    $buffer->drop($dropped);

    is_deeply [$emptied, $buffer->is_due(159), $taken->()],
      [[], !!0, [[session => $kept->sid]]];
  };

  it 'drops in a forked child without touching what its parent kept' => sub {
    my $session = $start->();
    $buffer->add($session);
    my $child = fork // die "fork: $!";
    if (!$child) {
      $buffer->drop($start->());
      require POSIX;
      POSIX::_exit($buffer->take_items ? 1 : 0);
    }
    waitpid $child, 0;

    is_deeply [$? >> 8, $taken->()], [0, [[session => $session->sid]]];
  };
};

describe 'Sentry::Internal::Client::Buffer::Spans' => sub {
  it 'needs the dynamic sampling context of the traces it sends' => sub {
    is_deeply [
      map {
        my @args = (interval => 5, @$_);
        eval { Sentry::Internal::Client::Buffer::Spans->new(@args); 1 }
          ? undef
          : $@ =~ s/ at .*//sr
      } [],
      [sampling_context_of => {}],
      [sampling_context_of => sub ($root) { {} }]
      ],
      [
          'Sentry::Internal::Client::Buffer::Spans: missing required arguments'
        . ' sampling_context_of',
        'Sentry::Internal::Client::Buffer::Spans: invalid argument'
        . ' sampling_context_of, a HASH reference: not a code reference',
        undef
      ];
  };
};

runtests;
