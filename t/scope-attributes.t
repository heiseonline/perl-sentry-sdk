use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Sentry::Internal::Scope::Attributes;

describe 'Sentry::Internal::Scope::Attributes' => sub {
  it 'sets and removes attributes, keeping copies of values as given' => sub {
    my $attributes = Sentry::Internal::Scope::Attributes->new;
    my @duration = (value => 3600, unit => 'second');
    my $list = [1, 2];
    my @returned = (
      $attributes->set('app.flag' => !!1),
      $attributes->set_all({
        'app.duration' => { @duration },
        'app.list' => $list,
        x => 1,
      }),
      $attributes->remove('x'),
      $attributes->remove('unknown'),
      $attributes->set('app.gone' => 1)->set('app.gone' => undef),
    );
    push $list->@*, 3;

    is_deeply [(map { $_ == $attributes } @returned), $attributes->to_hash],
      [
        (!!1) x 5,
        {
          'app.flag' => !!1,
          'app.duration' => { @duration },
          'app.list' => [1, 2],
        },
      ];
  };

  # As the normalizer breaks them when the attributes are sent; references
  # that are no cycle stay
  it 'copies cyclic values with the cycles broken' => sub {
    my %node = (name => 'a');
    my $shared = [1];
    $node{self} = \%node;
    $node{children} = [\%node, { parent => \%node }];
    $node{shared} = [$shared, $shared];
    local $SIG{__WARN__} = sub ($warning) { die $warning };

    my $copy = eval {
      Sentry::Internal::Scope::Attributes->new->set(tree => \%node)->to_hash;
    };

    is_deeply [$@, $copy],
      [
        '',
        {
          tree => {
            name => 'a',
            self => '[Circular ~]',
            children => ['[Circular ~]', { parent => '[Circular ~]' }],
            shared => [[1], [1]],
          },
        },
      ];
  };

  # As the normalizer of logs and metrics spends its budget of nodes: what
  # is left over becomes its marker
  it 'copies at most as many values as an event may have' => sub {
    my @values = ((1) x 99_999, [1], { a => 1 });

    is_deeply(
      Sentry::Internal::Scope::Attributes->new->set(big => \@values)->to_hash,
      { big => [(1) x 99_999, '[Array]', '[Object]'] },
    );
  };

  # Shared references would expand exponentially: 2**22 lists. The copy
  # ends at the budget, the rest left out.
  it 'copies values sharing references within the budget' => sub {
    my $shared = 1;
    $shared = [$shared, $shared] for 1 .. 22;
    local $SIG{ALRM} = sub { die "too slow\n" };
    alarm 5;
    my %count = eval {
      my $copy =
        Sentry::Internal::Scope::Attributes->new->set(
          tree => $shared,
        )->to_hash->{tree};
      my %seen;
      my @todo = ($copy);
      while (@todo) {
        my $value = shift @todo;
        if (ref $value) {
          $seen{list}++;
          push @todo, $value->@*;
        } else {
          $seen{$value}++;
        }
      }
      %seen;
    };
    alarm 0;

    is_deeply [$@, \%count],
      ['', { list => 50_008, 1 => 49_994, '[Array]' => 15 }];
  };

  it 'clones independently' => sub {
    my $original = Sentry::Internal::Scope::Attributes->new->set(a => 1);
    my $clone = $original->clone->set(b => 2);
    $original->set(c => 3);

    is_deeply [$original->to_hash, $clone->to_hash],
      [{ a => 1, c => 3 }, { a => 1, b => 2 }];
  };

  # Spec: foundations/state-management/scopes/attributes/#scope-precedence
  it 'merges those of scopes, later ones taking precedence' => sub {
    my $merged = Sentry::Internal::Scope::Attributes->merged(
      Sentry::Internal::Scope::Attributes->new->set_all({
        a => 'global',
        b => 'global',
      }),
      Sentry::Internal::Scope::Attributes->new->set(b => 'isolation'),
      Sentry::Internal::Scope::Attributes->new,
    );

    is_deeply $merged->to_hash, { a => 'global', b => 'isolation' };
  };

  it 'applies to logs and metrics, those given with them first' => sub {
    my $attributes = Sentry::Internal::Scope::Attributes->new->set_all({
      a => 'scope',
      b => 'scope',
      'sentry.sdk.name' => 'other',
      'sentry.timestamp.sequence' => 1,
    });

    is_deeply
      [$attributes->with({ b => 'log', c => 'log' }), $attributes->with(undef)],
      [
        { a => 'scope', b => 'log', c => 'log' },
        { a => 'scope', b => 'scope' },
      ];
  };

  it 'applies to spans where they have none of their own' => sub {
    my $attributes = Sentry::Internal::Scope::Attributes->new->set_all({
      a => 'scope',
      b => 'scope',
      'sentry.segment.name' => 'other',
    });
    my %span = (b => 'span', 'sentry.segment.name' => 'job');

    is_deeply $attributes->apply_to(\%span), {
      a => 'scope',
      b => 'span',
      'sentry.segment.name' => 'job',
    };
  };
};

runtests;
