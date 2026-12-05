use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Base;

use Test::More;

{

  package My::Thing;
  use Sentry::Base -base;

  has name => 'default';
  has [qw(left right)];
  has items   => sub ($self) { [$self->name] };
  has counter => sub { state $calls = 0; ++$calls };
}

{

  package My::Child;
  use Sentry::Base 'My::Thing';

  has extra => 1;
}

{

  package My::Counter;
  use Sentry::Base -base;

  has count => undef;

  sub count ($self, @value) {
    return $self->{count} // 0 if !@value;
    $self->{count} = $value[0] +0;
    return $self;
  }
}

subtest 'constructor' => sub {
  is_deeply(My::Thing->new(name => 'a', left => 1),
    bless { name => 'a', left => 1 }, 'My::Thing');
  is_deeply(My::Thing->new({ name => 'b' }),
    bless { name => 'b' }, 'My::Thing');
  is_deeply(My::Thing->new, bless {}, 'My::Thing');
  is ref My::Thing->new->new, 'My::Thing', 'called on an object';
};

subtest 'accessors' => sub {
  my $thing = My::Thing->new;

  is $thing->left, undef, 'no default';
  ok !exists $thing->{left}, 'reading without default does not store';
  is $thing->name,               'default';
  is $thing->left(3),            $thing, 'setters chain';
  is $thing->right(undef)->left, 3;

  is_deeply $thing->name('x')->items, ['x'], 'lazy default gets the object';
  is $thing->counter, 1;
  is $thing->counter, 1, 'built once';
  is(My::Thing->new(counter => undef)->counter,
    undef, 'an undef value is no reason to build');
};

subtest 'inheritance' => sub {
  my $child = My::Child->new;
  is_deeply [$child->isa('My::Thing'), $child->isa('Sentry::Base')], [1, 1];
  is_deeply [$child->extra, $child->name], [1, 'default'];
};

subtest 'attributes with an accessor of their own' => sub {
  is_deeply [
    My::Counter->new->count,
    My::Counter->new->count('3')->{count},
    [Sentry::Base::attributes('My::Counter')]
    ],
    [0, 3, ['count']];

  ok !eval { My::Counter::has(count => 1); 1 };
  like $@,
    qr/Attribute "count" has an accessor of its own, it takes no default/;
};

subtest 'invalid declarations' => sub {
  ok !eval { My::Thing::has(bad => []); 1 };
  like $@, qr/Default has to be a code reference or constant value/;
  ok !eval { My::Thing::has('1bad'); 1 };
  like $@, qr/Attribute "1bad" invalid/;
};

subtest 'pragmas' => sub {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };

  my $code = <<'CODE';
package My::Pragmas;
use Sentry::Base;
sub add ($x, $y) { return $x + $y }
add(1, 2);
CODE
  is eval $code, 3, 'signatures';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
  is_deeply \@warnings, [], 'no experimental warnings';

  ok !eval "package My::Pragmas; use Sentry::Base; \$undeclared = 1; 1",    ## no critic (BuiltinFunctions::ProhibitStringyEval)
    'strict';
};

subtest 'only the features it needs' => sub {
  ok eval "package My::Features; use Sentry::Base; state \$x; 1",           ## no critic (BuiltinFunctions::ProhibitStringyEval)
    'state';
  ok !eval "package My::Features; use Sentry::Base; given (1) { } 1",       ## no critic (BuiltinFunctions::ProhibitStringyEval)
    'no switch';
};

subtest 'classes do not pass the pragmas on' => sub {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };

  my $code = <<'CODE';
no strict;
no feature 'signatures';
package My::Lax;
BEGIN { My::Thing->import }
$undeclared = 1;
sub max($$) { $_[0] > $_[1] ? $_[0] : $_[1] }
max(1, 2);
CODE
  is eval $code, 2, 'no strict, prototypes';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
  is_deeply [\@warnings, \@My::Lax::ISA], [[], []];
};

done_testing;
