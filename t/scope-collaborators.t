use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Capture                                qw(stderr_of);
use Local::Fork                                   qw(in_child);
use Local::Scopes                                 qw(fresh_scopes);
use Sentry::Internal::Scope::Breadcrumbs          ();
use Sentry::Internal::Scope::TraceState           ();
use Sentry::Internal::Scope::UnitOfWork           ();
use Sentry::Internal::Tracing::PropagationContext ();
use Sentry::Options                               ();
use Sentry::Scope                                 ();

sub options (%options) {
  return Sentry::Options->new({ max_breadcrumbs => 3, %options });
}

sub crumb ($message) {
  return { message => $message, timestamp => 1 };
}

sub filled ($options, @messages) {
  my $buffer = Sentry::Internal::Scope::Breadcrumbs->new;
  $buffer->add(crumb($_), undef, $options) for @messages;
  return $buffer;
}

sub messages ($buffer) {
  return [map { $_->{message} } $buffer->items->@*];
}

describe 'Sentry::Internal::Scope::Breadcrumbs' => sub {
  it 'keeps the newest max_breadcrumbs, oldest first' => sub {
    is_deeply messages(filled(options(), 1 .. 5)), [3, 4, 5];
  };

  it 'adds what before_breadcrumb returns, with the hint' => sub {
    my @hints;
    my $options = options(
      before_breadcrumb => sub ($crumb, $hint) {
        push @hints, $hint;
        return $crumb->{message} eq 'secret' ? undef : $crumb;
      }
    );
    my $buffer = filled($options, 'secret');
    $buffer->add(crumb('kept'), { from => 'test' }, $options);

    is_deeply [messages($buffer), \@hints],
      [['kept'], [{}, { from => 'test' }]];
  };

  it 'drops the breadcrumb if before_breadcrumb dies' => sub {
    my $buffer;
    my $stderr = stderr_of {
      $buffer
        = filled(options(before_breadcrumb => sub { die "broken\n" }), 'lost');
    };

    is_deeply [$buffer->is_empty, $stderr],
      [
        !!1,
        "[Sentry] ERROR: before_breadcrumb failed, dropping the breadcrumb: "
        . "broken\n"
      ];
  };

  it 'hands out copies of its list' => sub {
    my $buffer = filled(options(), 'a');
    push $buffer->items->@*, crumb('pushed');

    is_deeply messages($buffer), ['a'];
  };

  it 'has clones of their own' => sub {
    my $buffer = filled(options(), 'a');
    my $clone  = $buffer->clone;
    $clone->add(crumb('clone'), undef, options());
    $buffer->add(crumb('buffer'), undef, options());

    is_deeply [messages($buffer), messages($clone)],
      [['a', 'buffer'], ['a', 'clone']];
  };

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/breadcrumbs/:
# in the order added, never sorted by timestamp
  it
    'merges the buffers of scopes in the order their breadcrumbs were added' =>
    sub {
      my ($global, $isolation, $current)
      = map { Sentry::Internal::Scope::Breadcrumbs->new } 1 .. 3;
      $isolation->add(crumb('isolation 1'), undef, options());
      $global->add(crumb('global'), undef, options());
      $current->add(crumb('current'), undef, options());
      $isolation->add(crumb('isolation 2'), undef, options());

      is_deeply messages(Sentry::Internal::Scope::Breadcrumbs->merged(
        [$global, $isolation, $current], 3
      )),
      ['global', 'current', 'isolation 2'];
    };

  it 'hides what the buffers below held when cleared from the merge' => sub {
    my $below   = filled(options(), 'before');
    my $cleared = filled(options(), 'own');
    $cleared->clear($below);
    $below->add(crumb('after'), undef, options());
    $cleared->add(crumb('own after'), undef, options());

    is_deeply [
      messages($cleared),
      messages(Sentry::Internal::Scope::Breadcrumbs->merged(
        [$below, $cleared], 10))
      ],
      [['own after'], ['after', 'own after']];
  };
};

describe 'Sentry::Internal::Scope::TraceState' => sub {
  it 'makes its trace when first read, once' => sub {
    my $state = Sentry::Internal::Scope::TraceState->new;

    is $state->propagation_context, $state->propagation_context;
  };

  it 'has clones sharing the trace, without owner' => sub {
    my $state = Sentry::Internal::Scope::TraceState->of_process;
    my $clone = $state->clone;

    is_deeply [
      $clone->propagation_context == $state->propagation_context,
      $clone->owner, defined $state->owner
      ],
      [!!1, undef, !!1];
  };

  it 'forgets its trace when cleared, not its owner' => sub {
    my $state  = Sentry::Internal::Scope::TraceState->of_process;
    my $before = $state->propagation_context;
    my $owner  = $state->owner;

    my $cleared = $state->cleared;

    is_deeply [$cleared->propagation_context != $before, $cleared->owner],
      [!!1, $owner];
  };

  it 'starts a trace of its own in a forked child of its owner' => sub {
    my $state  = Sentry::Internal::Scope::TraceState->of_process;
    my $parent = $state->propagation_context->trace_id->to_string;
    my $clone  = $state->clone;

    my ($child, $of_clone) = in_child(sub {
      (
        $state->propagation_context->trace_id->to_string,
        $clone->propagation_context->trace_id->to_string
      );
    });

    is_deeply [$child ne $parent, $of_clone], [!!1, $parent];
  };
};

describe 'Sentry::Internal::Scope::UnitOfWork' => sub {
  my $request = bless {}, 'My::Request';
  my $session = bless {}, 'My::Session';

  it 'begins a unit of work with the data of the one before' => sub {
    my $before = Sentry::Internal::Scope::UnitOfWork->new(
      request          => $request,
      session          => $session,
      integration_data => { 'My::Plugin' => 1 },
    );
    my $begun = $before->begun(session => undef);
    $begun->integration_data->{'My::Other'} = 1;

    is_deeply [
      $before->is_started,       $begun->is_started,
      $begun->request,           $begun->session,
      $before->integration_data, $begun->integration_data
      ],
      [
        !!0, !!1, $request, undef,
        { 'My::Plugin' => 1 },
        { 'My::Plugin' => 1, 'My::Other' => 1 }
      ];
  };

  it 'merges the request and session of the last unit that has one' => sub {
    my $other  = bless {}, 'My::Request';
    my $merged = Sentry::Internal::Scope::UnitOfWork->merged(
      Sentry::Internal::Scope::UnitOfWork->new(request => $other),
      Sentry::Internal::Scope::UnitOfWork->new(
        request => $request,
        session => $session
      ),
      Sentry::Internal::Scope::UnitOfWork->new,
    );

    is_deeply $merged,
      bless({ is_started => !!0, request => $request, session => $session },
        'Sentry::Internal::Scope::UnitOfWork');
  };

  it 'merges to none if no unit has a request or session' => sub {
    is_deeply [
      Sentry::Internal::Scope::UnitOfWork->merged(
        Sentry::Internal::Scope::UnitOfWork->new
      ),
      Sentry::Internal::Scope::UnitOfWork->merged,
      ],
      [undef, undef];
  };
};

describe 'The unit of work of scopes' => sub {
  before each => sub { fresh_scopes() };

  it 'is shared by clones, e.g. the threads of a request' => sub {
    my $isolation = Sentry::Scope->get_isolation_scope->start_unit_of_work;
    my $clone     = $isolation->clone;
    $clone->set_session(bless {}, 'My::Session');

    is $isolation->session, $clone->session;
  };

  it 'is shared by clones also if not read before, with its data' => sub {
    my $scope = Sentry::Scope->get_isolation_scope;
    my $clone = $scope->clone;
    $clone->set_session(bless {}, 'My::Session');
    $clone->integration_data->{'My::Plugin'} = 1;

    is_deeply [$scope->session == $clone->session, $scope->integration_data],
      [!!1, { 'My::Plugin' => 1 }];
  };

  # A unit of work forked from a request's is still the request's
  it 'begins in an isolation scope of its own with the request before' =>
    sub {
      my $request = bless {}, 'My::Request';
      my $outer   = Sentry::Scope->get_isolation_scope;
      $outer->start_unit_of_work(request => $request);
      my ($inner, $inner_request)
      = Sentry::Scope->with_isolation_scope(
        sub ($isolation) { ($isolation->unit_of_work, $isolation->request) });

      is_deeply [
        $inner != $outer->unit_of_work,
        $inner->is_started,
        $inner_request == $request
      ],
      [!!1, !!1, !!1];
    };

  it 'is none of the process outside of requests' => sub {
    is_deeply [
      Sentry::Scope->get_isolation_scope->unit_of_work->is_started,
      Sentry::Scope->get_isolation_scope->request
      ],
      [!!0, undef];
  };
};

runtests;
