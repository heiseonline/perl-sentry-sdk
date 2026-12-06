use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

BEGIN {
  eval { require Future; 1 } or plan skip_all => 'Future not installed';
}

use Future;
use Local::Event qw(message_event);
use Local::Match qw(is_matching of_type timestamp);
use Sentry::Scope;
use Sentry::SDK;
use Sentry::Test;

# With the default integrations, as an application gets them
my $sentry = Sentry::Test->start;

# An object called as code
package Local::Callable {
  use Sentry::Internal::Base;
  use overload '&{}' => sub ($self, @) { $self->{cb} }, fallback => 1;
  sub new ($class) { return bless {}, $class }
}

# The tag "unit" of the isolation scope in effect, e.g. in a callback
sub unit () { Sentry::Scope->get_isolation_scope->tags->{unit} // 'process' }

sub in_unit ($name, $code) {
  return Sentry::Scope->with_isolation_scope(sub ($scope) {
    $scope->set_tag(unit => $name);
    return $code->();
  });
}

# Registers a callback via $register on a pending future in the unit
# "registered", settles the future via $settle outside of it and returns the
# units the callback ran in, and the one in effect afterwards
sub seen_by_callback ($register, $settle) {
  my @seen;
  my $future = Future->new;
  my $chain  = in_unit(
    registered => sub {
      $register->($future, sub (@) { push @seen, unit; return Future->done });
    }
  );
  $settle->($future);
  return [@seen, unit];
}

my $done = sub ($future) { $future->done(1) };
my $fail = sub ($future) { $future->fail('broken') };

describe 'Sentry::Integration::Future with '
  . (Future->isa('Future::XS') ? 'Future::XS' : 'Future::PP') => sub {
    before each => sub { $sentry->reset };

    describe
    'runs callbacks of pending futures in the scopes they were registered in'
    => sub {
      my %callbacks = (
        on_done     => [sub ($f, $cb) { $f->on_done($cb) },     $done],
        on_fail     => [sub ($f, $cb) { $f->on_fail($cb) },     $fail],
        on_ready    => [sub ($f, $cb) { $f->on_ready($cb) },    $done],
        then        => [sub ($f, $cb) { $f->then($cb) },        $done],
        else        => [sub ($f, $cb) { $f->else($cb) },        $fail],
        catch       => [sub ($f, $cb) { $f->catch($cb) },       $fail],
        followed_by => [sub ($f, $cb) { $f->followed_by($cb) }, $done],
        then_with_f => [sub ($f, $cb) { $f->then_with_f($cb) }, $done],
        transform   => [
          sub ($f, $cb) {
            $f->transform(done => sub (@) { $cb->(); 1 });
          },
          $done
        ],
      );

      for my $name (sort keys %callbacks) {
        it $name => sub {
          is_deeply seen_by_callback($callbacks{$name}->@*),
          [qw(registered process)];
        };
      }
    };

    it 'binds callable objects' => sub {
      my $callable = Local::Callable->new;
      is_deeply seen_by_callback(
        sub ($f, $cb) { $callable->{cb} = $cb; $f->on_done($callable) }, $done),
      [qw(registered process)];
    };

    it
    'runs callbacks of settled futures right away, in the scopes in effect' =>
    sub {
      my @seen;
      my $future = Future->done(1);
      in_unit(
        caller => sub {
          $future->on_done(sub (@) { push @seen, unit });
        }
      );

      is_deeply [@seen, unit], [qw(caller process)];
    };

    it 'keeps parallel units of work apart' => sub {
      my %future = map { ($_ => Future->new) } qw(a b);
      my @seen;
      for my $name (qw(a b)) {
        in_unit(
          $name => sub {
            $future{$name}->on_done(sub (@) {
              Sentry::Scope->get_isolation_scope->set_tag(step => "$name done");
              push @seen, [unit, Sentry::Scope->get_isolation_scope->tags];
            });
          }
        );
      }
      $future{b}->done;
      $future{a}->done;

      is_deeply [@seen, [unit, Sentry::Scope->get_isolation_scope->tags]],
      [
        ['b',       { unit => 'b', step => 'b done' }],
        ['a',       { unit => 'a', step => 'a done' }],
        ['process', {}],
      ];
    };

    it 'gives events captured in callbacks the data of their unit of work' =>
    sub {
      my $future = Future->new;
      in_unit(
        job => sub {
          Sentry::SDK->add_breadcrumb({ message => 'started' });
          $future
          ->on_done(sub (@) { Sentry::SDK->capture_message('finished') });
        }
      );
      $future->done;

      is_matching $sentry->events,
      [
        message_event(
          message     => 'finished',
          tags        => { unit => 'job' },
          modules     => of_type('HASH'),
          breadcrumbs =>
          { values => [{ message => 'started', timestamp => timestamp() }] },
        )
      ];
    };

    it 'leaves callbacks alone without a client' => sub {
      Sentry::Test->stop;
      Sentry::SDK->init({ dsn => '' });
      my $seen = seen_by_callback(sub ($f, $cb) { $f->on_done($cb) }, $done);
      $sentry = Sentry::Test->start;

      is_deeply $seen, [qw(process process)];
    };

    describe 'with Future::AsyncAwait' => sub {
      my $async = eval <<~'PERL';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
      use Future::AsyncAwait;
      async sub ($future, $seen) {
        push $seen->@*, unit;
        await $future;
        push $seen->@*, unit;
        return unit;
      };
      PERL

      it 'resumes async subs in the scopes they awaited in' => sub {
        plan skip_all => 'Future::AsyncAwait not installed' if !$async;
        my $future = Future->new;
        my @seen;
        my $result = in_unit(job => sub { $async->($future, \@seen) });
        push @seen, unit;
        $future->done;

        is_deeply [@seen, $result->get, unit],
        [qw(job process job job process)];
      };

      my $async_span = eval <<~'PERL';    ## no critic (BuiltinFunctions::ProhibitStringyEval)
      use Future::AsyncAwait;
      async sub ($future) {
        my $span = Sentry::SDK->start_span({ name => 'job' });
        Sentry::Scope->get_current_scope->set_tag(step => 'job');
        await $future;
        my @seen = (Sentry::SDK->get_current_span == $span,
          Sentry::Scope->get_current_scope->tags);
        $span->end;
        return \@seen;
      };
      PERL

      # A span forks the current scope where it starts: in the async sub
      it 'keeps a span started in an async sub active in it across awaits' =>
      sub {
        plan skip_all => 'Future::AsyncAwait not installed' if !$async_span;
        my $future = Future->new;
        my $result = $async_span->($future);
        $future->done;

        is_deeply $result->get, [!!1, { step => 'job' }];
      };
    };
  };

runtests;
