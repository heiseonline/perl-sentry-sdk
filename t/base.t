use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Hermetic;
use Sentry::Internal::Base;

use Local::Capture qw(stderr_of);
use Test::More;

{
  package My::Thing;
  use Sentry::Internal::Base -base;

  has name => (is => 'rw', default => 'default');
  has [qw(left right)] => (is => 'rw');
  has items => (is => 'lazy', default => sub ($self) { [$self->name] });
  has counter => (is => 'lazy', default => sub {
    state $calls = 0;
    ++$calls;
  });
}

{
  package My::Child;
  use Sentry::Internal::Base 'My::Thing';

  has extra => (default => 1);
}

{
  package My::Counter;
  use Sentry::Internal::Base -base;

  has 'count';

  sub count($self, @value) {
    return $self->{count} // 0 if !@value;
    $self->{count} = $value[0] + 0;
    return $self;
  }
}

{
  package My::Lenient;
  use Sentry::Internal::Base -base;

  has 'name';
  Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'warn');

  package My::LenientChild;
  use Sentry::Internal::Base 'My::Lenient';

  package My::Wider;
  use Sentry::Internal::Base -base;

  has 'name';
  sub arguments($class) {
    ($class->SUPER::arguments, 'alias');
  }

  package My::Strict;
  use Sentry::Internal::Base -base;

  has 'name';
  Sentry::Internal::Base::unknown_arguments(__PACKAGE__, 'die');

  package My::Picky;
  use Sentry::Internal::Base -base;

  has 'name';
  Sentry::Internal::Base::unknown_arguments(__PACKAGE__, sub ($class, @names) {
    die "$class takes no @names\n";
  });

  package My::PickyChild;
  use Sentry::Internal::Base 'My::Picky';

  # Subclasses of the application, without Sentry::Internal::Base
  package My::Free;
  use parent -norequire, 'My::Thing';

  package My::Checked;
  use parent -norequire, 'My::Strict';
}

subtest 'unknown arguments' => sub {
  my @errors = map {
    my ($class, @args) = $_->@*;
    eval {
      $class->new(@args);
      1;
    }
      ? ''
      : $@;
  } [qw(My::Thing nmae a)],
    ['My::Thing', { nmae => 'a', lfet => 1 }],
    [qw(My::Child nmae a)],
    [qw(My::Checked nmae a)];
  my $at = qr/ at \Q${\ __FILE__}\E line \d+\.\n\z/;

  like $errors[0], qr/\AMy::Thing: unknown arguments nmae$at/, 'die';
  like $errors[1],
    qr/\AMy::Thing: unknown arguments lfet nmae$at/,
    'all of them, also in a hash ref';
  like $errors[2], qr/\AMy::Child: unknown arguments nmae$at/, 'in subclasses';
  like $errors[3],
    qr/\AMy::Checked: unknown arguments nmae$at/,
    'in subclasses of the application if asked for';

  is_deeply
    [My::Free->new(nmae => 'a'), My::Wider->new(name => 'a', alias => 'b')],
    [
      bless({ nmae => 'a', name => 'default' }, 'My::Free'),
      bless({ name => 'a', alias => 'b' }, 'My::Wider'),
    ],
    'pass in subclasses of the application and as arguments of a class';

  ok !eval {
    Sentry::Internal::Base::unknown_arguments('My::Thing', 'ignore');
    1;
  };
  like $@,
    qr/\AUnknown arguments either die or warn \(or a code ref decides\), not ignore at /;
};

subtest 'unknown arguments of classes that reject them their own way' => sub {
  my @errors = map {
    eval {
      $_->new(name => 'a', nmae => 'b', colour => 'c');
      1;
    }
      ? ''
      : $@
  } qw(My::Picky My::PickyChild);

  is_deeply \@errors, [
    "My::Picky takes no colour nmae\n",
    "My::PickyChild takes no colour nmae\n",
  ];
};

subtest 'unknown arguments of classes that ignore them' => sub {
  my @objects;
  my $stderr = stderr_of {
    push @objects, My::Lenient->new(name => 'a', nmae => 'b') for 1 .. 2;
    push @objects, My::Lenient->new(name => 'a', colour => 'c');
    push @objects, My::LenientChild->new(nmae => 'b');
  };

  is_deeply [\@objects, $stderr],
    [
      [
        (bless { name => 'a' }, 'My::Lenient') x 3,
        bless({}, 'My::LenientChild'),
      ],
      "[Sentry] WARNING: My::Lenient: ignoring unknown arguments nmae\n" .
        "[Sentry] WARNING: My::Lenient: ignoring unknown arguments colour\n" .
        "[Sentry] WARNING: My::LenientChild: ignoring unknown arguments nmae\n",
    ];
};

# Unknown keys of span contexts may come from data
subtest 'a bounded number of warnings about them' => sub {
  my $stderr = stderr_of { My::Lenient->new("key$_" => 1) for 1 .. 200; };
  my $warnings = () = $stderr =~ /WARNING/g;

  ok $warnings > 0 && $warnings <= 100, "$warnings warnings";
};

subtest 'constructor' => sub {
  is_deeply(
    My::Thing->new(name => 'a', left => 1),
    bless { name => 'a', left => 1 }, 'My::Thing',
  );
  is_deeply(
    My::Thing->new({ name => 'b' }),
    bless { name => 'b' }, 'My::Thing',
  );
  is_deeply(My::Thing->new, bless { name => 'default' }, 'My::Thing');
  is ref My::Thing->new->new, 'My::Thing', 'called on an object';
};

subtest 'accessors' => sub {
  my $thing = My::Thing->new;

  is $thing->left, undef, 'no default';
  ok !exists $thing->{left}, 'reading without default does not store';
  is $thing->name, 'default';
  is $thing->left(3), $thing, 'setters chain';
  is $thing->right(undef)->left, 3;

  is_deeply $thing->name('x')->items, ['x'], 'lazy default gets the object';
  is $thing->counter, 1;
  is $thing->counter, 1, 'built once';
  is(
    My::Thing->new(counter => undef)->counter,
    undef,
    'an undef value is no reason to build',
  );
};

subtest 'inheritance' => sub {
  my $child = My::Child->new;
  is_deeply [$child->isa('My::Thing'), $child->isa('Sentry::Internal::Base')],
    [1, 1];
  is_deeply [$child->extra, $child->name], [1, 'default'];
};

subtest 'attributes with an accessor of their own' => sub {
  is_deeply
    [
      My::Counter->new->count,
      My::Counter->new->count('3')->{count},
      [Sentry::Internal::Base::attributes('My::Counter')],
    ],
    [0, 3, ['count']];

  ok !eval {
    My::Counter::has(count => (default => 1));
    1;
  };
  like $@,
    qr/Attribute "count" has an accessor of its own, it takes no default/;
};

subtest 'invalid declarations' => sub {
  ok !eval {
    My::Thing::has(bad => (default => []));
    1;
  };
  like $@, qr/Default has to be a code reference or constant value/;
  ok !eval {
    My::Thing::has('1bad');
    1;
  };
  like $@, qr/Attribute "1bad" invalid/;
};

{
  package My::Declared;
  use Sentry::Internal::Base -base;

  has 'plain';
  has required => (required => 1);
  has number => (
    isa => sub ($value) {
      die "not a number\n" if $value !~ /\A[0-9]+\z/;
      0 + $value;
    },
  );
  has eager => (default => sub ($self) {
    $My::Declared::built++;
    [$self->required];
  });
  has lazy => (is => 'lazy', default => sub ($self) {
    $My::Declared::built++;
    'lazy';
  });
  has rw => (is => 'rw', default => sub ($self) {
    $My::Declared::built++;
    'rw';
  });
}

subtest 'required arguments' => sub {
  my @errors = map {
    my @args = $_->@*;
    eval {
      My::Declared->new(@args);
      1;
    }
      ? undef
      : $@ =~ s/ at .*//sr;
  } [], [required => undef], [required => 0];

  is_deeply \@errors,
    [
      'My::Declared: missing required arguments required',
      'My::Declared: missing required arguments required',
      undef,
    ],
    'undef is as missing, other false values are not';
};

subtest 'isa: checked and kept as the validator returns it, by new only' => sub {
  my $error = eval {
    My::Declared->new(required => 1, number => 'x');
    1;
  }
    ? undef
    : $@;
  my $object = My::Declared->new(required => 1, number => '007');
  my $unset = My::Declared->new(required => 1, number => undef);

  like $error,
    qr/\AMy::Declared: invalid argument number, 'x': not a number at \Q${\ __FILE__}\E line \d+\.\n\z/;
  is_deeply [$object->number, $unset->number], [7, undef];
};

subtest 'defaults: in new, but when first read for lazy and rw ones' => sub {
  local $My::Declared::built = 0;
  my $object = My::Declared->new(required => 'r');
  my $built = $My::Declared::built;

  is_deeply
    [
      $built,
      $object->eager,
      $object->lazy,
      $object->lazy,
      $object->rw,
      $My::Declared::built,
    ],
    [1, ['r'], 'lazy', 'lazy', 'rw', 3];
};

{
  package My::Ordered;
  use Sentry::Internal::Base -base;

  # Built in the order of the names, unless one reads the other first
  has a_full => (default => sub ($self) { $self->b_base . '!' });
  has b_base => (default => sub ($self) { uc $self->c_given });
  has 'c_given';
}

subtest 'defaults reading attributes built later' => sub {
  is_deeply(
    My::Ordered->new(c_given => 'x'),
    bless { a_full => 'X!', b_base => 'X', c_given => 'x' }, 'My::Ordered',
  );
};

subtest 'read-only accessors die when given a value' => sub {
  my $object = My::Declared->new(required => 1, plain => 'p');
  my @errors = map {
    my $name = $_;
    eval {
      $object->$name('x');
      1;
    }
      ? undef
      : $@ =~ s/ at .*//sr;
  } qw(plain eager lazy rw);

  is_deeply [\@errors, $object->plain, $object->rw],
    [
      [
        'My::Declared->plain is read-only',
        'My::Declared->eager is read-only',
        'My::Declared->lazy is read-only',
        undef,
      ],
      'p',
      'x',
    ];
};

subtest 'invalid declarations of has' => sub {
  my @errors = map {
    my @declaration = $_->@*;
    eval {
      My::Thing::has(@declaration);
      1;
    }
      ? undef
      : $@ =~ s/ at .*//sr;
  } [odd => 'default'],
    [unknown => (lazy => 1)],
    [is => (is => 'ro_rw')],
    [lazy => (is => 'lazy', default => 1)],
    [both => (required => 1, default => 1)],
    [isa => (isa => 'Str')];

  is_deeply \@errors, [
    'has odd: key => value pairs after the name',
    'has: unknown keys lazy',
    'has: is takes ro, rw or lazy, not "ro_rw"',
    'A lazy attribute needs a code reference as default',
    'A required attribute takes no default',
    'isa has to be a code reference',
  ];
};

subtest 'pragmas' => sub {
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };

  my $code = <<'CODE';
package My::Pragmas;
use Sentry::Internal::Base;
sub add ($x, $y) { return $x + $y }
add(1, 2);
CODE
  is eval $code, 3, 'signatures'; ## no critic (BuiltinFunctions::ProhibitStringyEval)
  is_deeply \@warnings, [], 'no experimental warnings';

  ok !eval "package My::Pragmas; use Sentry::Internal::Base; \$undeclared = 1; 1", ## no critic (BuiltinFunctions::ProhibitStringyEval)
    'strict';
};

subtest 'only the features it needs' => sub {
  ok eval "package My::Features; use Sentry::Internal::Base; state \$x; 1", ## no critic (BuiltinFunctions::ProhibitStringyEval)
    'state';
  ok !eval 'package My::Features; use Sentry::Internal::Base; given (1) { } 1', ## no critic (BuiltinFunctions::ProhibitStringyEval)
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
  is eval $code, 2, 'no strict, prototypes'; ## no critic (BuiltinFunctions::ProhibitStringyEval)
  is_deeply [\@warnings, \@My::Lax::ISA], [[], []];
};

{
  package My::Clean;
  use Sentry::Internal::Base -base;
  use Scalar::Util qw(blessed reftype);
  use constant LIMIT => 3;

  has 'name';
  our $reftype = 'kept';
  our @blessed = ('kept');
  sub own($self) {
    return blessed($self) . ' ' . LIMIT;
  }
  sub alias :prototype($);
  *alias = \&Scalar::Util::looks_like_number;
  Sentry::Internal::Base::clean_namespace(__PACKAGE__);
}

subtest 'clean_namespace' => sub {
  my $object = My::Clean->new(name => 'x');
  no warnings 'once';
  is_deeply
    [
      $object->own,
      $object->name,
      (
        map { !!My::Clean->can($_) } qw(
          blessed reftype has true false own name LIMIT alias
        )
      ),
      $My::Clean::reftype,
      \@My::Clean::blessed,
    ],
    [
      'My::Clean 3',
      'x',
      !!0,
      !!0,
      !!0,
      !!0,
      !!0,
      !!1,
      !!1,
      !!1,
      !!1,
      'kept',
      ['kept'],
    ],
    'removes imports and has; keeps own subs, constants, aliases made on purpose and variables';
};

subtest 'true and false' => sub {
  no warnings; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
  is_deeply
    [
      true,
      false,
      map { !defined &builtin::is_bool || builtin::is_bool($_) } true, false,
    ],
    [!!1, !!0, !!1, !!1],
    "perl's booleans, which perls from 5.36 on know as such";
};

done_testing;
