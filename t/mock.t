use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Mock qw(spy stub stub_env);
use Time::HiRes ();

# The test helpers replacing methods and environment variables
# (Local::Mock). Some examples check what the one before left: they run in
# the order of their definition.

{

  package My::Parent;
  sub new   ($class)       { bless {}, $class }
  sub greet ($self, $name) {"hello $name"}

  package My::Child;
  our @ISA   = ('My::Parent');
  our $greet = 'a variable of the same name';
  sub own ($self) {'own'}

  package My::Autoloaded;
  our $AUTOLOAD;
  sub new ($class) { bless {}, $class }

  sub AUTOLOAD ($self, @args) {
    my $name = $AUTOLOAD =~ s/.*:://r;
    return if $name eq 'DESTROY';
    return "autoloaded $name(@args)";
  }
}

my $Child = My::Child->new;

describe 'stub' => sub {
  it 'replaces an own method and records its calls' => sub {
    my $calls
      = stub('My::Child', 'own', sub ($self, @args) {"stubbed @args"});

    is_deeply [$Child->own(1, 2), $calls->calls],
      ['stubbed 1 2', [[$Child, 1, 2]]];
  };

  it 'restored the own method after the example' => sub {
    is $Child->own, 'own';
  };

  it 'replaces an inherited method in the class only' => sub {
    stub('My::Child', 'greet', sub ($self, $name) {"hi $name"});

    is_deeply [$Child->greet('you'), My::Parent->new->greet('you')],
      ['hi you', 'hello you'];
  };

  it 'leaves the inherited method inherited again' => sub {
    no strict 'refs';
    is_deeply [
      My::Child->can('greet') == \&My::Parent::greet,
      defined &{"My::Child::greet"},
      $My::Child::greet,
      ],
      [!!1, !!0, 'a variable of the same name'];
  };

  it 'replaces a method AUTOLOAD serves' => sub {
    stub('My::Autoloaded', 'fly', sub ($self) {'stubbed'});

    is_deeply [My::Autoloaded->new->fly, My::Autoloaded->new->swim],
      ['stubbed', 'autoloaded swim()'];
  };

  it 'leaves the method to AUTOLOAD again' => sub {
    is_deeply [My::Autoloaded->can('fly'), My::Autoloaded->new->fly],
      [undef, 'autoloaded fly()'];
  };

  it 'restores nested stubs of a method in turn' => sub {
    stub('My::Child', 'own', sub ($self) {'outer'});
    stub('My::Child', 'own', sub ($self) {'inner'});

    is $Child->own, 'inner';
  };

  it 'restored nested stubs to the own method' => sub {
    is $Child->own, 'own';
  };

  it 'keeps the prototype of a function' => sub {
    stub('Time::HiRes', 'time', sub () {42});

    is_deeply [Time::HiRes::time(), prototype \&Time::HiRes::time], [42, ''];
  };

  it 'restored the function with its prototype' => sub {
    isnt Time::HiRes::time(), 42;
  };

  it 'needs code' => sub {
    like dies { stub('My::Child', 'own', 'value') },
      qr/\Astub needs a class, a method name and a code reference /;
  };
};

describe 'spy' => sub {
  it 'records the calls of an own method and calls it' => sub {
    my $calls = spy('My::Child', 'own');

    is_deeply [$Child->own, $calls->calls], ['own', [[$Child]]];
  };

  it 'calls the inherited method' => sub {
    my $calls = spy('My::Child', 'greet');

    is_deeply [$Child->greet('you'), $calls->calls],
      ['hello you', [[$Child, 'you']]];
  };

  it 'calls AUTOLOAD with the name of the method' => sub {
    my $object = My::Autoloaded->new;
    my $calls  = spy('My::Autoloaded', 'fly');

    is_deeply [$object->fly('high'), $calls->calls],
      ['autoloaded fly(high)', [[$object, 'high']]];
  };

  it 'left no method behind' => sub {
    is_deeply [My::Child->can('own') == \&My::Child::own,
      My::Autoloaded->can('fly')],
      [!!1, undef];
  };
};

describe 'stub_env' => sub {
  before all => sub {
    $ENV{LOCAL_MOCK_SET}     = 'before';
    $ENV{LOCAL_MOCK_DELETED} = 'before';
    delete $ENV{LOCAL_MOCK_NEW};
  };

  it 'sets and deletes environment variables' => sub {
    stub_env(
      LOCAL_MOCK_SET     => 'stubbed',
      LOCAL_MOCK_DELETED => undef,
      LOCAL_MOCK_NEW     => 'new'
    );

    is_deeply [
      @ENV{qw(LOCAL_MOCK_SET LOCAL_MOCK_NEW)},
      exists $ENV{LOCAL_MOCK_DELETED}
      ],
      ['stubbed', 'new', !!0];
  };

  it 'restored them after the example' => sub {
    is_deeply [
      @ENV{qw(LOCAL_MOCK_SET LOCAL_MOCK_DELETED)},
      exists $ENV{LOCAL_MOCK_NEW}
      ],
      ['before', 'before', !!0];
  };
};

runtests;
