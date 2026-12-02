# Before Mojo::Base: Test::Spec turns on all warnings, Mojo::Base then turns
# off those about signatures (experimental before perl 5.36)
use Test::Spec;
use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Sentry::Integration::Patcher qw(restore_all when_loaded);

# Test::Spec exports its own around()
sub patch_around { Sentry::Integration::Patcher::around(@_) }
use Capture::Tiny 'capture_stderr';
use Test::Exception;

{

  package My::Counter;
  use Mojo::Base -base, -signatures;

  has count => 0;

  sub increment ($self, $by = 1) {
    $self->count($self->count + $by);
    return wantarray ? ('list', $self->count) : $self->count;
  }
}

describe 'Sentry::Integration::Patcher' => sub {
  after each => sub { restore_all() };

  describe 'around()' => sub {
    it 'wraps a method once and passes the original' => sub {
      my @calls;
      for (1 .. 2) {
        patch_around(
          'My::Counter',
          increment => sub ($orig, @args) {
            push @calls, 'wrapper';
            return $orig->(@args);
          }
        );
      }

      my $counter = My::Counter->new;
      $counter->increment(2);

      is_deeply [\@calls, $counter->count], [['wrapper'], 2];
    };

    it 'stacks the wrappers of different owners, once per owner' => sub {
      my @calls;
      for my $owner (qw(inner inner outer)) {
        patch_around(
          'My::Counter',
          increment => sub ($orig, @args) {
            push @calls, $owner;
            return $orig->(@args);
          },
          $owner
        );
      }

      my $counter = My::Counter->new;
      $counter->increment(2);

      is_deeply [\@calls, $counter->count], [[qw(outer inner)], 2];
    };

    it 'is undone by restore_all()' => sub {
      my $original = My::Counter->can('increment');
      patch_around(
        'My::Counter',
        increment => sub ($orig, @args) { $orig->(@args) },
        $_
      ) for qw(first second);
      restore_all();

      is(My::Counter->can('increment'), $original);
    };

    it 'dies for unknown methods' => sub {
      throws_ok {
        patch_around('My::Counter', nope => sub { })
      }
      qr/no such method/;
    };
  };

  describe 'when_loaded()' => sub {
    it 'runs right away for loaded modules' => sub {
      my $ran = 0;
      local $INC{'My/Counter.pm'} = __FILE__;
      when_loaded('My::Counter' => sub { $ran++ });

      is $ran, 1;
    };

    it 'runs after the application loads the module' => sub {
      my @events;
      when_loaded(
        'Lazy::Module' => sub {
          push @events, 'patched ' . Lazy::Module->hello;
        }
      );
      push @events, 'before require';

      require Lazy::Module;
      push @events, 'after require';

      is_deeply [\@events,
        $INC{'Lazy/Module.pm'} =~ m{t/lib/Lazy/Module.pm$}],
        [['before require', 'patched hello', 'after require'], 1];
    };

    it 'catches up with modules loaded past the hook' => sub {
      my $ran = 0;
      when_loaded('Lazy::Elsewhere' => sub { $ran++ });
      $INC{'Lazy/Elsewhere.pm'} = __FILE__;
      Sentry::Integration::Patcher::run_pending();
      Sentry::Integration::Patcher::run_pending();

      is $ran, 1;
    };

    it 'leaves errors of the module to the application' => sub {
      my $ran = 0;
      when_loaded('Lazy::Broken' => sub { $ran++ });

      throws_ok { require Lazy::Broken } qr/Lazy::Broken is broken/;
      is $ran, 0;
    };

    it 'never lets a failing callback break the require' => sub {
      when_loaded('Lazy::Failing' => sub { die 'callback failed' });
      $INC{'Lazy/Failing.pm'} = __FILE__;

      my $stderr = capture_stderr {
        lives_ok { Sentry::Integration::Patcher::run_pending() };
      };
      like $stderr, qr/Instrumenting Lazy\/Failing\.pm failed/;
    };
  };
};

runtests;
