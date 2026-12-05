use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Fork  qw(in_child);
use Scalar::Util qw(refaddr weaken);
use Sentry::Scope;
use Sentry::Scope::Context;

sub named ($name) {
  return Sentry::Scope::Context->new(
    map { ($_ => Sentry::Scope->new(tags => { scope => "$name $_" })) }
      qw(isolation current));
}

# The scopes in effect, by the tags context() gave them
sub in_effect () {
  return [map { Sentry::Scope->$_->tags->{scope} }
      qw(get_isolation_scope get_current_scope)];
}

sub scopes ($name) {
  return ["$name isolation", "$name current"];
}

sub error_of ($code) {
  return eval { $code->(); 1 } ? undef : $@ =~ s/ at .*//sr;
}

describe 'Sentry::Scope::Context' => sub {
  before each => sub {
    # Not replace: tokens a case left would stay
    Sentry::Scope::Context->swap(named('outer'));
  };

  after all => sub {
    Sentry::Scope->_reset;
  };

  describe 'new()' => sub {
    it 'needs an isolation and a current scope' => sub {
      my $scope  = Sentry::Scope->new;
      my @errors = map {
        my %scopes = $_->@*;
        error_of(sub { Sentry::Scope::Context->new(%scopes) });
        } [isolation => $scope], [isolation => $scope, current => {}],
        [isolation => $scope, current => $scope, global => $scope];

      is_deeply \@errors,
        [
          (
            'Sentry::Scope::Context->new needs an isolation and a current scope'
          ) x 3
        ];
    };
  };

  it 'clones both scopes' => sub {
    my $context = named('original');
    my $clone   = $context->clone;
    $clone->isolation->set_tag(scope => 'changed');

    is_deeply [
      $clone->isolation != $context->isolation,
      $clone->current != $context->current,
      $context->isolation->tags,
      $clone->current->tags,
      ],
      [
        !!1, !!1,
        { scope => 'original isolation' },
        { scope => 'original current' }
      ];
  };

  describe 'run()' => sub {
    it 'calls the code with its arguments in the context' => sub {
      my @result = Sentry::Scope::Context->run(
        named('run'),
        sub (@args) {
          return (@args, in_effect());
        },
        1,
        2
      );

      is_deeply [\@result, in_effect()],
        [[1, 2, scopes('run')], scopes('outer')];
    };

    it 'restores the context before when the code dies' => sub {
      my $error = error_of(sub {
        Sentry::Scope::Context->run(named('run'), sub { die "failed\n" });
      });

      is_deeply [$error, in_effect()], ["failed\n", scopes('outer')];
    };

    it 'ends the tokens entered in the code' => sub {
      my $token;
      Sentry::Scope::Context->run(
        named('run'),
        sub {
          $token = Sentry::Scope::Context->enter(named('entered'));
        }
      );

      is_deeply [in_effect(), $token->restore, in_effect()],
        [scopes('outer'), !!0, scopes('outer')];
    };

    it 'needs a context, and changes nothing without' => sub {
      my $error = error_of(sub {
        Sentry::Scope::Context->run(undef, sub { });
      });

      is_deeply [$error, in_effect()],
        ['Not a Sentry::Scope::Context: undef', scopes('outer')];
    };
  };

  describe 'bind()' => sub {
    it 'runs the code in the context in effect when bound' => sub {
      my $bound = Sentry::Scope::Context->run(
        named('bound'),
        sub {
          Sentry::Scope::Context->bind(sub (@args) { [@args, in_effect()] });
        }
      );

      is_deeply [$bound->(1), in_effect()],
        [[1, scopes('bound')], scopes('outer')];
    };
  };

  describe 'enter()' => sub {
    it 'puts the context in effect until its token is restored' => sub {
      my $token  = Sentry::Scope::Context->enter(named('entered'));
      my $inside = in_effect();

      is_deeply [$inside, $token->restore, in_effect()],
        [scopes('entered'), !!1, scopes('outer')];
    };

    it 'restores a token once' => sub {
      my $token = Sentry::Scope::Context->enter(named('entered'));
      $token->restore;
      my $later = Sentry::Scope::Context->enter(named('later'));

      is_deeply [$token->restore, in_effect()], [!!0, scopes('later')];
      $later->restore;
    };

    it 'restores nested tokens in order' => sub {
      my $outer = Sentry::Scope::Context->enter(named('first'));
      my $inner = Sentry::Scope::Context->enter(named('second'));

      is_deeply [$inner->restore, in_effect(), $outer->restore, in_effect()],
        [!!1, scopes('first'), !!1, scopes('outer')];
    };

    it 'ends the tokens entered later with an earlier one' => sub {
      my $outer = Sentry::Scope::Context->enter(named('first'));
      my $inner = Sentry::Scope::Context->enter(named('second'));

      is_deeply [$outer->restore, in_effect(), $inner->restore, in_effect()],
        [!!1, scopes('outer'), !!0, scopes('outer')];
    };

    it 'tells apart tokens of the same context' => sub {
      my $context = named('same');
      my $outer   = Sentry::Scope::Context->enter($context);
      my $inner   = Sentry::Scope::Context->enter($context);

      is_deeply [$inner->restore, in_effect(), $outer->restore, in_effect()],
        [!!1, scopes('same'), !!1, scopes('outer')];
    };

    it 'restores nothing inside a block begun after it' => sub {
      my $token  = Sentry::Scope::Context->enter(named('entered'));
      my $inside = Sentry::Scope::Context->run(
        named('run'),
        sub {
          [$token->restore, in_effect()];
        }
      );

      is_deeply [$inside, in_effect(), $token->restore, in_effect()],
        [[!!0, scopes('run')], scopes('entered'), !!1, scopes('outer')];
    };

    it 'needs a context, and changes nothing without' => sub {
      my $error = error_of(sub { Sentry::Scope::Context->enter('context') });

      is_deeply [$error, in_effect()],
        ['Not a Sentry::Scope::Context: context', scopes('outer')];
    };

    it 'holds the contexts before it until restored' => sub {
      my $first = Sentry::Scope::Context->enter(named('first'));
      my $kept  = Sentry::Scope::Context->active;
      my $later = Sentry::Scope::Context->enter(named('later'));
      weaken $kept;
      my $held = defined $kept;
      $first->restore;

      is_deeply [$held, $kept, $later->restore], [!!1, undef, !!0];
    };

    it 'is restored by a forked child in its own memory' => sub {
      my $token = Sentry::Scope::Context->enter(named('entered'));
      my $child = in_child(sub { [$token->restore, in_effect()] });

      is_deeply [$child, in_effect(), $token->restore],
        [[!!1, scopes('outer')], scopes('entered'), !!1];
    };
  };

  describe 'replace()' => sub {
    it 'keeps the token before restoring what was before it' => sub {
      my $token    = Sentry::Scope::Context->enter(named('entered'));
      my $previous = Sentry::Scope::Context->replace(named('replaced'));
      my $inside   = in_effect();

      is_deeply [
        [map { $_->tags->{scope} } $previous->isolation, $previous->current],
        $inside,
        $token->restore,
        in_effect()
        ],
        [scopes('entered'), scopes('replaced'), !!1, scopes('outer')];
    };
  };

  describe 'swap()' => sub {
    it 'takes along the blocks and tokens of what it swaps out' => sub {
      my ($token, $saved);
      Sentry::Scope::Context->run(
        named('run'),
        sub {
          $token = Sentry::Scope::Context->enter(named('entered'));
          $saved = Sentry::Scope::Context->swap(named('other'));
          my $other = in_effect();
          Sentry::Scope::Context->swap($saved);
          $saved = [$other, in_effect(), $token->restore, in_effect()];
        }
      );

      is_deeply [$saved, in_effect()],
        [
          [scopes('other'), scopes('entered'), !!1, scopes('run')],
          scopes('outer')
        ];
    };

    it 'keeps interleaved threads apart, as Coro does with it' => sub {
      my $main = Sentry::Scope::Context->swap(named('a'));
      my $b;
      my @seen;
      Sentry::Scope::Context->run(
        named('a run'),
        sub {
          my $a_token = Sentry::Scope::Context->enter(named('a entered'));
          $b = Sentry::Scope::Context->swap($b // named('b'));
          push @seen, in_effect();
          my $b_token = Sentry::Scope::Context->enter(named('b entered'));
          $b = Sentry::Scope::Context->swap($b);
          push @seen, in_effect(), $a_token->restore, in_effect();
          $b = Sentry::Scope::Context->swap($b);
          push @seen, in_effect(), $b_token->restore, in_effect();
          $b = Sentry::Scope::Context->swap($b);
        }
      );
      push @seen, in_effect();
      Sentry::Scope::Context->swap($main);

      is_deeply [@seen, in_effect()],
        [
          scopes('b'),         scopes('a entered'),
          !!1,                 scopes('a run'),
          scopes('b entered'), !!1,
          scopes('b'),         scopes('a'),
          scopes('outer'),
        ];
    };

    it 'needs a context or what it returned' => sub {
      is_deeply [error_of(sub { Sentry::Scope::Context->swap(undef) }),
        in_effect()],
        ['Not a Sentry::Scope::Context: undef', scopes('outer')];
    };
  };

  describe 'Sentry::Scope' => sub {
    it 'gives the scopes of the context in effect' => sub {
      my $context = named('run');
      my $scopes  = Sentry::Scope::Context->run(
        $context,
        sub {
          [
            Sentry::Scope->get_isolation_scope,
            Sentry::Scope->get_current_scope
          ];
        }
      );

      is_deeply [map { refaddr $_ } $scopes->@*],
        [map { refaddr $_ } $context->isolation, $context->current];
    };

    it 'binds callbacks with bind_scopes, as before' => sub {
      my $bound = Sentry::Scope::Context->run(
        named('bound'),
        sub {
          Sentry::Scope->bind_scopes(sub { in_effect() });
        }
      );

      is_deeply $bound->(), scopes('bound');
    };

    it 'switches the scopes with set_scopes, as before' => sub {
      my $context = named('set');
      my @previous
        = Sentry::Scope->set_scopes($context->isolation, $context->current);

      is_deeply [[map { $_->tags->{scope} } @previous], in_effect()],
        [scopes('outer'), scopes('set')];
    };
  };
};

runtests;
