use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use DBI         ();
use IO::File    ();
use Local::Mock qw(hide spy stub stub_env wrap);
use Time::HiRes ();

# The test helpers replacing methods and environment variables
# (Local::Mock)

{

  package My::Parent;
  sub new   ($class)       { bless {}, $class }
  sub greet ($self, $name) {"hello $name"}

  package My::Child;
  our @ISA   = ('My::Parent');
  our $greet = 'a variable of the same name';
  sub own ($self) {'own'}

  # Compiled to call the inherited method through the glob of My::Child
  sub greet_compiled ($self) { My::Child::greet($self, 'compiled') }

  package My::Autoloaded;
  our $AUTOLOAD;
  sub new ($class) { bless {}, $class }
  sub declared;

  sub AUTOLOAD ($self, @args) {
    return if $AUTOLOAD =~ /::DESTROY\z/;
    return "$AUTOLOAD(@args)";
  }

  package My::Autoloaded::Child;
  our @ISA = ('My::Autoloaded');

  # Like DBI: the handle's method dispatches to the method of the
  # driver's class, with the handle as invocant, which is no instance of
  # that class
  package My::Driver::Base;
  sub work ($self) {'base work'}

  package My::Driver;
  our @ISA = ('My::Driver::Base');

  package My::Handle;
  our @ISA = ('My::Driver::Base');
  sub new ($class) { bless {}, $class }

  sub work ($self) {
    local our $Depth = ($Depth // 0) + 1;
    die "dispatched again\n" if $Depth > 1;
    return My::Driver->can('work')->($self);
  }
}

my $Child = My::Child->new;

# Runs $code with on_finish of its own, run at its end: the example sees
# afterwards what the next one would
sub finishing ($code) {
  local $Local::Spec::Finally = [];
  $code->();
  my @errors = Local::Spec::_finish();
  die @errors if @errors;
  return;
}

describe 'stub' => sub {
  it 'replaces an own method, records its calls, and restores it' => sub {
    my $own = \&My::Child::own;
    my @during;
    finishing(sub {
      my $calls
        = stub('My::Child', 'own', sub ($self, @args) {"stubbed @args"});
      @during = ($Child->own(1, 2), $calls->calls);
    });

    is_deeply [@during, $Child->own, \&My::Child::own == $own],
      ['stubbed 1 2', [[$Child, 1, 2]], 'own', !!1];
  };

  it
    'replaces an inherited method in the class only, inherited again after' =>
    sub {
      my @during;
      finishing(sub {
        stub('My::Child', 'greet', sub ($self, $name) {"hi $name"});
        @during = ($Child->greet('you'), My::Parent->new->greet('you'));
      });

      no strict 'refs';
      is_deeply [
        @during,
        My::Child->can('greet') == \&My::Parent::greet,
        defined &{"My::Child::greet"},
        $My::Child::greet, $Child->greet_compiled,
      ],
      [
        'hi you', 'hello you', !!1, !!0,
        'a variable of the same name',
        'hello compiled'
      ];
    };

  it 'replaces a method AUTOLOAD serves, AUTOLOAD serves it again after' =>
    sub {
      my @during;
      finishing(sub {
        stub('My::Autoloaded', 'fly', sub ($self) {'stubbed'});
        @during = (My::Autoloaded->new->fly, My::Autoloaded->new->swim);
      });

      is_deeply [@during, My::Autoloaded->can('fly'), My::Autoloaded->new->fly],
      ['stubbed', 'My::Autoloaded::swim()', undef, 'My::Autoloaded::fly()'];
    };

  it 'restores nested stubs of a method in turn' => sub {
    my @during;
    finishing(sub {
      stub('My::Child', 'own', sub ($self) {'outer'});
      finishing(sub {
        stub('My::Child', 'own', sub ($self) {'inner'});
        push @during, $Child->own;
      });
      push @during, $Child->own;
    });

    is_deeply [@during, $Child->own], ['inner', 'outer', 'own'];
  };

  it 'keeps the prototype of a function' => sub {
    my @during;
    finishing(sub {
      stub('Time::HiRes', 'time', sub () {42});
      @during = (Time::HiRes::time(), prototype \&Time::HiRes::time);
    });

    is_deeply [
      @during,
      prototype \&Time::HiRes::time,
      Time::HiRes::time() != 42
      ],
      [42, '', '', !!1];
  };

  it 'replaces nothing outside examples and hooks' => sub {
    my $error = do {
      local $Local::Spec::Finally;
      dies {
        stub('My::Child', 'own', sub ($self) {'stubbed'})
      };
    };

    is_deeply [$error =~ /\A(on_finish belongs in an example or a hook) /,
      $Child->own],
      ['on_finish belongs in an example or a hook', 'own'];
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

  it 'calls AUTOLOAD with the name perl would give it' => sub {
    my $object = My::Autoloaded::Child->new;
    my $calls  = spy('My::Autoloaded', 'fly');

    is_deeply [$object->fly('high'), $calls->calls],
      ['My::Autoloaded::Child::fly(high)', [[$object, 'high']]];
  };

  it 'calls the inherited method of its class for others as invocant' => sub {
    my $handle = My::Handle->new;
    my $calls  = spy('My::Driver', 'work');

    is_deeply [$handle->work, $calls->calls], ['base work', [[$handle]]];
  };

  it 'spies on a method a DBI driver inherits' => sub {
    my $dbh
      = DBI->connect('dbi:SQLite::memory:', '', '', { RaiseError => 1 });
    my $calls = spy('DBD::SQLite::db', 'selectrow_hashref');

    is_deeply [$dbh->selectrow_hashref('SELECT 1 AS one'), $calls->calls],
      [{ one => 1 }, [[$dbh, 'SELECT 1 AS one']]];
  };

  it 'calls an inherited XS method' => sub {
    my $file  = IO::File->new_tmpfile;
    my $calls = spy('IO::File', 'blocking');

    is_deeply [$file->blocking, $calls->calls], [1, [[$file]]];
  };

  it 'calls AUTOLOAD for a method only declared' => sub {
    my $calls = spy('My::Autoloaded', 'declared');

    is_deeply [My::Autoloaded->new->declared, scalar $calls->calls->@*],
      ['My::Autoloaded::declared()', 1];
  };
};

describe 'wrap' => sub {
  it 'calls the code with the original and the arguments, restored after' =>
    sub {
      my @during;
      finishing(sub {
        my $calls = wrap('My::Child', 'greet',
          sub ($greet, $self, $name) { uc $self->$greet($name) });
        @during = ($Child->greet('you'), $calls->calls);
      });

      is_deeply [@during, $Child->greet('you')],
      ['HELLO YOU', [[$Child, 'you']], 'hello you'];
    };
};

describe 'hide' => sub {
  it 'removes an own method until the end, inherited ones stay' => sub {
    my @during;
    finishing(sub {
      hide('My::Child',  'own');
      hide('My::Parent', 'greet');
      @during = (My::Child->can('own'), My::Child->can('greet'));
    });

    is_deeply [@during, $Child->own, $Child->greet('you')],
      [undef, undef, 'own', 'hello you'];
  };

  it 'needs a method of the class itself' => sub {
    like dies { hide('My::Child', 'greet') },
      qr/\AMy::Child::greet is no method of its own to hide /;
  };
};

describe 'stub_env' => sub {
  it 'sets and deletes environment variables, restored after' => sub {
    local $ENV{LOCAL_MOCK_SET}     = 'before';
    local $ENV{LOCAL_MOCK_DELETED} = 'before';
    delete local $ENV{LOCAL_MOCK_NEW};
    my @during;
    finishing(sub {
      stub_env(
        LOCAL_MOCK_SET     => 'stubbed',
        LOCAL_MOCK_DELETED => undef,
        LOCAL_MOCK_NEW     => 'new'
      );
      @during = (
        @ENV{qw(LOCAL_MOCK_SET LOCAL_MOCK_NEW)},
        exists $ENV{LOCAL_MOCK_DELETED}
      );
    });

    is_deeply [
      @during,
      @ENV{qw(LOCAL_MOCK_SET LOCAL_MOCK_DELETED)},
      exists $ENV{LOCAL_MOCK_NEW}
      ],
      ['stubbed', 'new', !!0, 'before', 'before', !!0];
  };
};

runtests;
