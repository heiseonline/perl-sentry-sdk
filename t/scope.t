use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Local::Options            qw(with_options);
use Local::Capture            qw(debug_log_of stderr_of);
use Local::Mock               qw(stub);
use Local::Scopes             qw(fresh_scopes);
use Data::Dumper              ();
use Scalar::Util              qw(refaddr);
use Sentry::Internal::Process ();
use Sentry::Attachment;
use Sentry::Client::NoOp;
use Sentry::FeatureFlags;
use JSON::PP ();
use Mock::Sentry::Client;
use Mock::Sentry::Transport::HTTP;
use Sentry::Client;
use Sentry::Scope;
use Sentry::Internal::TransactionSource;
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::Scope::Attributes;
use Sentry::Internal::Scope::Breadcrumbs ();
use Sentry::Internal::Scope::Trace       ();
use Sentry::Internal::Scope::TraceState  ();
use Sentry::Internal::Scope::UnitOfWork  ();
use Sentry::Options                      ();
use Sentry::Severity;
use Local::Fork                  qw(in_child);
use Fixture::AtGlobalDestruction qw(output_at_global_destruction);
use Sentry::Internal::Tracing::PropagationContext;
use Sentry::Tracing::Span;
use Sentry::Transport::Memory;

sub scope_state ($scope) {
  return {
    map { ($_ => scalar $scope->$_) }
      qw(breadcrumbs client contexts error_event_processors event_processors
      extra fingerprint last_event_id level span tags transaction_name user)
  };
}

sub _dump ($data) {
  return Data::Dumper->new([$data])->Sortkeys(1)->Indent(0)->Dump;
}

sub trace_ids (@scopes) {
  return [map { $_->propagation_context->trace_id->to_string } @scopes];
}

sub naming ($root) {
  return [$root->get_name, $root->name_source];
}

sub root_span (%fields) {
  my $trace = Sentry::Internal::Tracing::PropagationContext->new;
  return Sentry::Tracing::Span->new(
    propagation_context => $trace,
    trace_id            => $trace->trace_id,
    %fields
  );
}

# Takes what it captures, with the scope it is given
{

  package My::ScopeRecordingClient;
  use Sentry::Internal::Base 'Sentry::Client::NoOp';

  has scope => (is => 'rw');

  sub is_active ($self) { !!1 }

  sub capture_message ($self, @args) {
    $self->scope($args[-1]);
    return undef;
  }
}

# Of the trace events are linked by, as the client sends it
sub dynamic_sampling_context_of ($scope, $trace_id) {
  return Sentry::Internal::Scope::Trace::dynamic_sampling_context_of(
    $scope,
    Sentry::Internal::Client::Cores->of(
      $scope->client // Sentry::Scope->get_client
    ),
    $trace_id
  );
}

describe 'Sentry::Scope' => sub {
  my $scope;
  my $span;
  my $tx;

  before each => sub {
    Sentry::Internal::Process->reset_for_tests;

    $tx    = root_span();
    $span  = $tx->new_child('work');
    $scope = Sentry::Scope->new({ span => $span });
  };

  describe 'apply_to_event()' => sub {

    it 'sets the request the application set on the root span', sub {
      $scope->set_span(root_span(request => { url => 'http://example.com' }));
      my $event = $scope->apply_to_event({});

      is_deeply $event->{request}, { url => 'http://example.com' };
    };

    it 'takes the request from the root of a child span' => sub {
      my $root = root_span(request => { url => 'http://example.com/tx' });
      $scope->set_span($root->new_child('work'));

      my $event = $scope->apply_to_event({});

      is_deeply $event->{request}, { url => 'http://example.com/tx' };
    };

    it 'adds no request key without a request' => sub {
      $scope->set_span(Sentry::Tracing::Span->new);

      ok !exists $scope->apply_to_event({})->{request};
    };

    it 'names events after the root of the span' => sub {
      $tx->set_name('job', Sentry::Internal::TransactionSource::TASK);

      is $scope->apply_to_event({})->{transaction}, 'job';
    };

    it 'keeps the name the event has' => sub {
      $tx->set_name('job', Sentry::Internal::TransactionSource::TASK);

      is $scope->apply_to_event({ transaction => 'mine' })->{transaction},
        'mine';
    };

    it 'keeps the request of the event' => sub {
      my $event = $scope->apply_to_event({ request => { url => 'mine' } });

      is_deeply $event->{request}, { url => 'mine' };
    };

    describe 'level' => sub {
      it 'has no default level' => sub {
        my $event = $scope->apply_to_event({});

        is $event->{level}, undef;
      };

      it 'overrides the event level' => sub {
        $scope->set_level(Sentry::Severity::WARNING);
        my $event
          = $scope->apply_to_event({ level => Sentry::Severity::FATAL });

        is $event->{level}, 'warning';
      };
    };
  };

  describe 'trace context' => sub {
    my $tracing;

    before each => sub {
      $tracing = Mock::Sentry::Client->new(
        options => { max_breadcrumbs => 100, traces_sample_rate => 1 });
    };

    it 'is the one of the span while tracing is enabled' => sub {
      $tx    = root_span(sample_rate => 1);
      $span  = $tx->new_child('work');
      $scope = Sentry::Scope->new({ span => $span });
      $tx->set_name('/users', Sentry::Internal::TransactionSource::ROUTE);
      $scope->set_client($tracing);

      my $trace = $scope->apply_to_event({})->{contexts}{trace};

      # Deprecated: warns once
      my @contexts;
      my $stderr = stderr_of {
        push @contexts,
          $scope->dynamic_sampling_context_of($trace->{trace_id})
          for 1 .. 2;
      };
      my $context = {
        trace_id    => $tx->trace_id->to_string,
        sample_rand => sprintf('%.6f', $tx->propagation_context->sample_rand),
        sample_rate => '1',
        sampled     => 'true',
        transaction => '/users',
      };

      is_deeply [
        $trace, \@contexts,
        [$stderr =~ /^\[Sentry\] WARNING: (.*) at \S+ line \d+\.$/mg]
        ],
        [
          $span->get_trace_context,
          [$context, $context],
          [
              'Sentry::Scope->dynamic_sampling_context_of is deprecated and'
            . ' will be removed; Sentry::SDK->get_baggage carries the'
            . ' dynamic sampling context'
          ]
        ];
    };

    it 'comes from the propagation context without span' => sub {
      $scope->set_client($tracing)->set_span(undef);
      my $context = $scope->propagation_context;

      is_deeply [
        $scope->apply_to_event({})->{contexts}{trace},
        dynamic_sampling_context_of($scope, $context->trace_id->to_string),
        map { /\A[0-9a-f]+\z/ ? length : 0 } $context->trace_id,
        $context->span_id
        ],
        [
          {
            trace_id => $context->trace_id->to_string,
            span_id  => $context->span_id->to_string,
          },
          {
            trace_id    => $context->trace_id->to_string,
            sample_rand => sprintf('%.6f', $context->sample_rand),
            sample_rate => '1',
          },
          32, 16
        ];
    };

    # The span of disabled tracing would claim a sampling decision
    it 'comes from the propagation context while tracing is disabled' => sub {
      my $context = $scope->propagation_context;

      is_deeply [
        $scope->apply_to_event({})->{contexts}{trace},
        dynamic_sampling_context_of($scope, $context->trace_id->to_string)
        ],
        [
          {
            trace_id => $context->trace_id->to_string,
            span_id  => $context->span_id->to_string,
          },
          {
            trace_id    => $context->trace_id->to_string,
            sample_rand => sprintf('%.6f', $context->sample_rand),
          },
        ];
    };

    it 'stays the same in copies of the scope' => sub {
      $scope->set_span(undef);
      my $clone = $scope->clone;

      is_deeply $clone->apply_to_event({})->{contexts}{trace},
        $scope->apply_to_event({})->{contexts}{trace};
    };

    it 'is replaced by set_new_propagation_context()' => sub {
      my $before = $scope->propagation_context;

      isnt $scope->set_new_propagation_context->propagation_context->trace_id,
        $before->trace_id;
    };

    describe 'after a fork' => sub {
      my $process;

      before each => sub {
        fresh_scopes();
        $process = Sentry::Scope->get_isolation_scope;
      };

      # A prefork worker is a process of its own; a request keeps its trace,
      # also in a subprocess
      it 'starts a trace of its own in the scope of the process' => sub {
        my $request = $process->clone->set_new_propagation_context;
        my $parent  = trace_ids($process, $request);
        my ($child, $again)
          = in_child(
            sub { (trace_ids($process, $request), trace_ids($process)) });

        is_deeply [$child->[0] ne $parent->[0], $child->[1], $again],
          [!!1, $parent->[1], [$child->[0]]];
      };

      it 'keeps a trace the child set itself' => sub {
        is_deeply [
          in_child(sub {
            my $own = Sentry::Internal::Tracing::PropagationContext->new;
            $process->set_propagation_context($own);
            $process->propagation_context == $own;
          })
          ],
          [!!1];
      };

      it 'goes on with a trace the parent continued' => sub {
        my $trace_id = '771a43a4192642f0b136d5159a501700';
        $process->continue_trace(
          { 'sentry-trace' => "$trace_id-b0e6f15b45c36b12" });

        is_deeply [in_child(sub { trace_ids($process) })], [[$trace_id]];
      };
    };

    it 'keeps the trace context of the event' => sub {
      my $event = $scope->apply_to_event({
        contexts => { trace => { trace_id => 1 } } });

      is_deeply $event->{contexts}{trace}, { trace_id => 1 };
    };
  };

  describe 'global event processors' => sub {
    it 'defaults to an empty array ref' => sub {
      is_deeply Sentry::Scope::get_global_event_processors, [];
    };

    it 'adds an event processor' => sub {
      my $processor = sub ($event, $hint = undef) {
        return undef;
      };
      Sentry::Scope::add_global_event_processor($processor);

      is_deeply Sentry::Scope::get_global_event_processors, [$processor];
    };
  };

  describe 'set_transaction_name()' => sub {
    it 'renames the root of its span, with source custom' => sub {
      $scope->set_transaction_name('GET My::Page');

      is_deeply [naming($tx), $scope->apply_to_event({})->{transaction}],
        [['GET My::Page', 'custom'], 'GET My::Page'];
    };

    it 'takes the source given' => sub {
      $scope->set_transaction_name('checkout',
        Sentry::Internal::TransactionSource::VIEW);

      is_deeply naming($tx), ['checkout', 'view'];
    };

    it 'renames the root span of the current scope on the isolation scope' =>
      sub {
        Sentry::Scope->with_isolation_scope(sub ($isolation) {
          Sentry::Scope->get_current_scope->set_span($span);
          $isolation->set_transaction_name('GET My::Page');
        });

        is_deeply naming($tx), ['GET My::Page', 'custom'];
      };

    it 'names errors after the root span, whichever scope renamed it last' =>
      sub {
        my @names = Sentry::Scope->with_isolation_scope(sub ($isolation) {
          my $current = Sentry::Scope->get_current_scope->set_span($span);
          $current->set_transaction_name('current');
          $isolation->set_transaction_name('isolation');
          return map { $_->apply_to_event({})->{transaction} } $current,
          $isolation;
        });

        is_deeply [naming($tx), @names],
        [['isolation', 'custom'], 'isolation', 'isolation'];
      };

    it 'leaves the root spans of other scopes alone' => sub {
      Sentry::Scope->with_isolation_scope(sub ($) {
        Sentry::Scope->get_current_scope->set_span($span);
        Sentry::Scope->new->set_transaction_name('elsewhere');
      });

      is_deeply naming($tx), ['', undef];
    };

    it 'removes the name of the scope with undef, not the root span\'s' =>
      sub {
        $tx->set_name('job', Sentry::Internal::TransactionSource::TASK);
        $scope->set_transaction_name(undef);

        is_deeply [naming($tx), $scope->transaction_name],
        [['job', 'task'], undef];
      };
  };

  describe 'attributes' => sub {
    my %given;
    my $context;

    before each => sub {
      my $flags = Sentry::FeatureFlags->new;
      $flags->set('new-checkout' => 1);
      $context = Sentry::Internal::Tracing::PropagationContext->new;
      %given   = (
        attachments =>
          [Sentry::Attachment->new(bytes => 'x', filename => 'a.txt')],
        attributes =>
          Sentry::Internal::Scope::Attributes->new->set('app.tenant' => 'acme'),
        breadcrumb_buffer => Sentry::Internal::Scope::Breadcrumbs->new->add(
          { message => 'crumb', timestamp => 1 }, undef,
          Sentry::Options->new
        ),
        client                 => Sentry::Client::NoOp->new,
        contexts               => { order => { id => 42 } },
        error_event_processors => [sub { $_[0] }],
        event_processors       => [sub { $_[0] }],
        extra                  => { job => 'import' },
        feature_flags          => $flags,
        fingerprint            => ['{{ default }}', 'import'],
        last_event_id          => 'c0ffee',
        level                  => Sentry::Severity::FATAL,
        span                   => $span,
        tags                   => { tenant => 'acme' },
        trace_state            =>
          Sentry::Internal::Scope::TraceState->new->with_propagation_context(
            $context),
        transaction_name   => 'import',
        transaction_source =>
          Sentry::Internal::TransactionSource::TASK->value,
        unit_of_work => Sentry::Internal::Scope::UnitOfWork->new(
          request          => bless({}, 'My::Request'),
          session          => bless({}, 'My::Session'),
          integration_data => { 'My::Plugin' => { a => 1 } },
        ),
        user => { id => 1 },
      );
    };

    # What happened to each value: the same, a copy, or another one. Read
    # from the object: an accessor makes defaults.
    my $compared = sub ($scope) {
      return {
        map {
          my ($was, $is) = ($given{$_}, $scope->{$_});
          my $how
            = !defined $is
            ? 'none'
            : ref $is ? refaddr $is == refaddr $was
              ? 'same'
              : _dump($is) eq _dump($was) ? 'copy'
              : 'other'
            : $is eq $was ? 'same'
            :               'other';
          ($_ => $how)
        } keys %given
      };
    };

    it 'are all set in these tests' => sub {
      is_deeply [sort keys %given],
        [Sentry::Internal::Base::attributes('Sentry::Scope')];
    };

    it 'are read-only' => sub {
      my $scope = Sentry::Scope->new;
      is_deeply [
        map {
          my $name = $_;
          eval { $scope->$name($given{$name}); 1 } ? $name : ();
        } sort keys %given
        ],
        [];
    };

    it 'are copied, cloned, shared or left out by clone()' => sub {
      is_deeply $compared->(Sentry::Scope->new(%given)->clone),
        {
          attachments            => 'copy',
          attributes             => 'copy',
          breadcrumb_buffer      => 'copy',
          client                 => 'same',
          contexts               => 'copy',
          error_event_processors => 'copy',
          event_processors       => 'copy',
          extra                  => 'copy',
          feature_flags          => 'copy',
          fingerprint            => 'copy',
          last_event_id          => 'same',
          level                  => 'same',
          span                   => 'same',
          tags                   => 'copy',
          trace_state            => 'same',
          transaction_name       => 'same',
          transaction_source     => 'same',
          unit_of_work           => 'same',
          user                   => 'copy',
        };
    };

    it 'are removed by clear(), except those of integrations' => sub {
      my $scope = Sentry::Scope->new(%given)->clear;

      is_deeply [
        $compared->($scope), $scope->breadcrumbs,
        $scope->propagation_context == $context
        ],
        [
          {
            attachments            => 'none',
            attributes             => 'none',
            breadcrumb_buffer      => 'same',
            client                 => 'same',
            contexts               => 'none',
            error_event_processors => 'same',
            event_processors       => 'same',
            extra                  => 'none',
            feature_flags          => 'none',
            fingerprint            => 'none',
            last_event_id          => 'same',
            level                  => 'none',
            span                   => 'none',
            tags                   => 'none',
            trace_state            => 'other',
            transaction_name       => 'none',
            transaction_source     => 'none',
            unit_of_work           => 'same',
            user                   => 'none',
          },
          [],
          !!0
        ];
    };

    it 'are merged for events, but for those of a single scope' => sub {
      fresh_scopes();
      my $client = My::ScopeRecordingClient->new;
      Sentry::Scope->new(%given, client => $client)->capture_message('x');
      my $merged = $client->scope;

      is_deeply {
        (
          map { ($_ => $merged->$_) }
            qw(attachments attributes breadcrumbs client contexts
            error_event_processors event_processors extra feature_flags
            fingerprint level request session span tags transaction_name
            transaction_source user)
        ),
        propagation_context => $merged->propagation_context
          == Sentry::Scope->get_isolation_scope->propagation_context,
        },
        {
          (
            map { ($_ => $given{$_}) }
            qw(attachments attributes contexts error_event_processors
            event_processors extra feature_flags fingerprint level span tags
            transaction_name transaction_source user)
          ),
          breadcrumbs         => $given{breadcrumb_buffer}->items,
          client              => $client,
          request             => $given{unit_of_work}->request,
          session             => $given{unit_of_work}->session,
          propagation_context => !!1,
        };
    };
  };

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/attributes/#setting-attributes
  describe 'set_attribute(), set_attributes(), remove_attribute()' => sub {
    it 'set and remove attributes, values as given' => sub {
      my $scope    = Sentry::Scope->new;
      my @duration = (value => 3600, unit => 'second');
      my $list     = [1, 2];
      my @returned = (
        $scope->set_attribute('app.flag' => !!1),
        $scope->set_attributes(
          { 'app.duration' => {@duration}, 'app.list' => $list, x => 1 }
        ),
        $scope->remove_attribute('x'),
        $scope->remove_attribute('unknown'),
        $scope->set_attribute('app.gone' => 1)
          ->set_attribute('app.gone' => undef),
      );
      push $list->@*, 3;

      is_deeply [(map { $_ == $scope } @returned),
        $scope->attributes->to_hash],
        [
          (!!1) x 5,
          {
            'app.flag'     => !!1,
            'app.duration' => {@duration},
            'app.list'     => [1, 2],
          }
        ];
    };
  };

  describe 'clone()' => sub {
    it 'copies all fields and shares the span' => sub {
      $scope->set_user({ id => 1 });
      $scope->set_tag(foo => 'bar');
      $scope->add_breadcrumb({ message => 'crumb' });

      my $clone = $scope->clone;

      is_deeply [scope_state($clone), $clone->span == $scope->span],
        [scope_state($scope), 1];
    };

    it 'does not write through to the original' => sub {
      my $clone = $scope->clone;
      $clone->set_tag(foo => 'bar');
      $clone->set_extra(foo => 'bar');
      $clone->set_context(foo => {});
      $clone->add_breadcrumb({ message => 'crumb' });
      $clone->add_event_processor(sub { });

      is_deeply [
        $scope->tags,     $scope->extra,
        $scope->contexts, $scope->breadcrumbs,
        $scope->event_processors
        ],
        [{}, {}, {}, [], []];
    };
  };

  describe 'clear()' => sub {
    it 'resets the data and keeps the event processors' => sub {
      my $processor       = sub { $_[0] };
      my $error_processor = sub { $_[0] };
      my $trace_id        = $scope->propagation_context->trace_id;
      $scope->add_event_processor($processor);
      $scope->add_error_processor($error_processor);
      $scope->set_tag(foo => 'bar');
      $scope->set_extra(foo => 'bar');
      $scope->set_context(foo => {});
      $scope->set_user({ id => 1 });
      $scope->set_level(Sentry::Severity::FATAL);
      $scope->set_fingerprint(['fp']);
      $scope->set_transaction_name('tx');
      $scope->add_breadcrumb({ message => 'crumb' });

      $scope->clear;

      is_deeply [
        scope_state($scope),
        $scope->propagation_context->trace_id ne $trace_id
        ],
        [
          {
            breadcrumbs            => [],
            client                 => undef,
            contexts               => {},
            error_event_processors => [$error_processor],
            event_processors       => [$processor],
            extra                  => {},
            fingerprint            => [],
            last_event_id          => undef,
            level                  => undef,
            span                   => undef,
            tags                   => {},
            transaction_name       => undef,
            user                   => undef,
          },
          1
        ];
    };
  };

  describe 'set_extras' => sub {
    it 'merges the given extras' => sub {
      $scope->set_extra(existing => 1);
      $scope->set_extras({ foo => 'bar', baz => 'qux' });

      is_deeply $scope->extra, { existing => 1, foo => 'bar', baz => 'qux' };
    };
  };

  describe 'fingerprint' => sub {
    it 'wraps a scalar event fingerprint and appends the scope fingerprint' =>
      sub {
        $scope->set_fingerprint(['scope']);
        my $event = $scope->apply_to_event({ fingerprint => 'event' });

        is_deeply $event->{fingerprint}, ['event', 'scope'];
      };

    it 'removes an empty fingerprint' => sub {
      my $event = $scope->apply_to_event({ fingerprint => [] });

      ok !exists $event->{fingerprint};
    };
  };

  describe 'update()' => sub {
    it 'applies all supported capture context keys' => sub {
      $scope->update({
        contexts    => { os  => { name => 'Linux' } },
        extra       => { foo => 'bar' },
        fingerprint => ['my-group'],
        level       => Sentry::Severity::WARNING,
        tags        => { tag => 'value' },
        user        => { id  => 1 },
      });

      is_deeply {
        contexts    => $scope->contexts,
        extra       => $scope->extra,
        fingerprint => $scope->fingerprint,
        level       => $scope->level,
        tags        => $scope->tags,
        user        => $scope->user,
        },
        {
          contexts    => { os  => { name => 'Linux' } },
          extra       => { foo => 'bar' },
          fingerprint => ['my-group'],
          level       => 'warning',
          tags        => { tag => 'value' },
          user        => { id  => 1 },
        };
    };

    it 'ignores unknown keys' => sub {
      my $before = $scope->clone;
      my $stderr = stderr_of {
        $scope->update({ unknown => 1, tags => { foo => 'bar' } })
      };
      like $stderr, qr/Ignoring unknown capture context key 'unknown'/;

      is_deeply [$scope->tags, { scope_state($scope)->%*, tags => {} }],
        [{ foo => 'bar' }, { scope_state($before)->%*, tags => {} }];
    };
  };

  describe 'add_breadcrumb' => sub {

    sub with_client_options (%options) {
      Sentry::Scope->get_global_scope->set_client(
        Sentry::Client->new(options => \%options));
    }

    after each => sub {
      fresh_scopes();
    };

    it 'limits breadcrumb items' => sub {
      with_client_options(max_breadcrumbs => 2);

      $scope->add_breadcrumb({ message => 'foo' });
      $scope->add_breadcrumb({ message => 'bar' });
      $scope->add_breadcrumb({ message => 'baz' });

      is_deeply [map { $_->{message} } $scope->breadcrumbs->@*],
        [qw(bar baz)];
    };

    it 'keeps none with max_breadcrumbs 0' => sub {
      with_client_options(max_breadcrumbs => 0);

      $scope->add_breadcrumb({ message => 'foo' });

      is_deeply $scope->breadcrumbs, [];
    };

    it 'adds a timestamp without changing the given breadcrumb' => sub {
      with_client_options();
      my %breadcrumb = (message => 'foo');
      $scope->add_breadcrumb(\%breadcrumb);

      is_deeply [\%breadcrumb, [sort keys $scope->breadcrumbs->[0]->%*]],
        [{ message => 'foo' }, [qw(message timestamp)]];
    };

    it 'passes breadcrumbs and hints through before_breadcrumb' => sub {
      with_client_options(
        before_breadcrumb => sub ($crumb, $hint) {
          return undef if $crumb->{message} eq 'drop';
          return { message => "$crumb->{message} $hint->{extra}" };
        }
      );

      $scope->add_breadcrumb({ message => 'drop' });
      $scope->add_breadcrumb({ message => 'keep' }, { extra => 'hinted' });

      is_deeply $scope->breadcrumbs, [{ message => 'keep hinted' }];
    };

    it 'adds to the breadcrumbs before_breadcrumb left the scope' => sub {
      with_client_options(
        before_breadcrumb => sub ($crumb, $) {
          $scope->clear_breadcrumbs if $crumb->{message} eq 'reset';
          return { message => $crumb->{message} };
        }
      );

      $scope->add_breadcrumb({ message => 'old' });
      $scope->add_breadcrumb({ message => 'reset' });

      is_deeply $scope->breadcrumbs, [{ message => 'reset' }];
    };

    it 'drops the breadcrumb if before_breadcrumb dies' => sub {
      with_client_options(before_breadcrumb => sub { die "broken\n" });

      my $stderr = stderr_of { $scope->add_breadcrumb({ message => 'foo' }) };

      is_deeply [$scope->breadcrumbs, $stderr],
        [
          [],
          "[Sentry] ERROR: before_breadcrumb failed, dropping the breadcrumb: "
          . "broken\n"
        ];
    };
  };

  describe 'breadcrumbs of events' => sub {
    before each => sub {
      $scope->set_client(Sentry::Client->new);
      $scope->add_breadcrumb({ message => 'crumb', timestamp => 1 });
    };

    it 'are copies of the breadcrumbs of the scope' => sub {
      my $event = $scope->apply_to_event({});
      $event->{breadcrumbs}[0]{message} = 'changed';

      is_deeply $scope->breadcrumbs, [{ message => 'crumb', timestamp => 1 }];
    };

  };

  describe 'scopes in effect' => sub {
    my $transport;

    before each => sub {
      fresh_scopes();
      $transport = Mock::Sentry::Transport::HTTP->new;
      Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
        transport => $transport,
        options   => { max_breadcrumbs => 3 }
      ));
    };

    after each => sub {
      fresh_scopes();
    };

    sub sent_event ($transport) {
      my $event = $transport->events_sent->[-1];
      return { map { ($_ => $event->{$_}) }
          qw(breadcrumbs extra fingerprint level tags transaction user) };
    }

    sub crumb ($message, $timestamp) {
      return { message => $message, timestamp => $timestamp };
    }

    # As events carry them: wrapped, as the spec recommends
    sub crumbs (@breadcrumbs) {
      return { values => \@breadcrumbs };
    }

    it 'are merged into events: global < isolation < current < capture' =>
      sub {
        my $global    = Sentry::Scope->get_global_scope;
        my $isolation = Sentry::Scope->get_isolation_scope;
        my $current   = Sentry::Scope->get_current_scope;
        my @processed;
        for my $scope ($global, $isolation, $current) {
          my $name
          = $scope == $global    ? 'global'
          : $scope == $isolation ? 'isolation'
          :                        'current';
          $scope->set_tags({ $name => 1, winner => $name });
          $scope->set_extra(winner => $name);
          $scope->set_user({ id => $name });
          $scope->set_level($name eq 'current'
            ? Sentry::Severity::FATAL
            : Sentry::Severity::DEBUG);
          $scope->set_transaction_name($name);
          $scope->set_fingerprint([$name]) if $name ne 'current';
          $scope->add_event_processor(
            sub ($event, $) {
              push @processed, $name;
              $event;
            }
          );
        }
        $global->add_breadcrumb(crumb('global', 2));
        $isolation->add_breadcrumb(crumb('isolation', 1));
        $current->add_breadcrumb(crumb('current', 3));

        Sentry::Scope->get_current_scope->capture_message('merged', undef,
          { capture_context => { tags => { winner => 'capture' } } });

        is_deeply [sent_event($transport), \@processed],
        [
          {
            breadcrumbs => crumbs(
              crumb('global',    2),
              crumb('isolation', 1),
              crumb('current',   3)
            ),
            extra       => { winner => 'current' },
            fingerprint => ['isolation'],
            level       => 'fatal',
            tags        =>
            { global => 1, isolation => 1, current => 1, winner => 'capture' },
            transaction => 'current',
            user        => { id => 'current' },
          },
          [qw(global isolation current)]
        ];
      };

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/breadcrumbs/:
# never sorted by timestamp
    it 'keep the newest max_breadcrumbs breadcrumbs of all scopes' => sub {
      Sentry::Scope->get_isolation_scope->add_breadcrumb(crumb($_, $_))
        for 1, 3, 5;
      Sentry::Scope->get_current_scope->add_breadcrumb(crumb($_, $_))
        for 2, 4;

      Sentry::Scope->get_current_scope->capture_message('limited');

      is_deeply sent_event($transport)->{breadcrumbs},
        crumbs(map { crumb($_, $_) } 5, 2, 4);
    };

    it 'keep breadcrumbs with timestamps as text in their place' => sub {
      my @warnings;
      local $SIG{__WARN__} = sub { push @warnings, @_ };
      my $text = '2024-01-01T00:00:00Z';
      Sentry::Scope->get_isolation_scope->add_breadcrumb($_)
        for crumb('first', 1), crumb('text', $text);
      Sentry::Scope->get_current_scope->add_breadcrumb(crumb('second', 2));

      Sentry::Scope->get_current_scope->capture_message('mixed');

      is_deeply [sent_event($transport)->{breadcrumbs}, \@warnings],
        [
          crumbs(crumb('first', 1), crumb('text', $text), crumb('second', 2)),
          []
        ];
    };

    it 'link errors by the propagation context of the isolation scope' =>
      sub {
        my $context = Sentry::Scope->get_isolation_scope->propagation_context;

        Sentry::Scope->get_current_scope->capture_message('linked');

        my $trace = $transport->events_sent->[0]{contexts}{trace};
        is_deeply $trace, $context->get_trace_context;
      };

    describe 'clear_breadcrumbs() in with_scope()' => sub {
      before each => sub {
        Sentry::Scope->get_global_scope->add_breadcrumb(crumb('global', 1));
        Sentry::Scope->get_isolation_scope->add_breadcrumb(
          crumb('isolation', 2));
      };

      it 'hides the breadcrumbs of all scopes from its events' => sub {
        Sentry::Scope->with_scope(sub ($scope) {
          $scope->add_breadcrumb(crumb('current', 3));
          $scope->clear_breadcrumbs;
          Sentry::Scope->get_current_scope->capture_message('cleared');
        });

        is sent_event($transport)->{breadcrumbs}, undef;
      };

      it 'keeps breadcrumbs added afterwards to any scope' => sub {
        Sentry::Scope->with_scope(sub ($scope) {
          $scope->clear_breadcrumbs;
          Sentry::Scope->get_isolation_scope->add_breadcrumb(
            crumb('isolation later', 4));
          $scope->add_breadcrumb(crumb('current later', 5));
          Sentry::Scope->get_current_scope->capture_message('cleared');
        });

        is_deeply sent_event($transport)->{breadcrumbs},
          crumbs(crumb('isolation later', 4), crumb('current later', 5));
      };

      it 'leaves the events outside of the block alone' => sub {
        Sentry::Scope->with_scope(sub ($scope) {
          $scope->clear_breadcrumbs;
        });
        Sentry::Scope->get_current_scope->capture_message('outside');

        is_deeply sent_event($transport)->{breadcrumbs},
          crumbs(crumb('global', 1), crumb('isolation', 2));
      };

      it 'applies to nested blocks' => sub {
        Sentry::Scope->with_scope(sub ($scope) {
          $scope->clear_breadcrumbs;
          Sentry::Scope->with_scope(sub ($) {
            Sentry::Scope->get_current_scope->capture_message('nested');
          });
        });

        is sent_event($transport)->{breadcrumbs}, undef;
      };
    };

    it 'clear_breadcrumbs() of the isolation scope hides global ones' => sub {
      Sentry::Scope->get_global_scope->add_breadcrumb(crumb('global', 1));
      Sentry::Scope->with_isolation_scope(sub ($isolation) {
        $isolation->clear_breadcrumbs;
        $isolation->add_breadcrumb(crumb('request', 2));
        Sentry::Scope->get_current_scope->capture_message('request');
      });

      is_deeply sent_event($transport)->{breadcrumbs},
        crumbs(crumb('request', 2));
    };

    it 'remember the last event id in the isolation scope' => sub {
      my $event_id
        = Sentry::Scope->get_current_scope->capture_message('remembered');

      is_deeply [
        Sentry::Scope->get_isolation_scope->last_event_id,
        Sentry::Scope->get_current_scope->last_event_id
        ],
        [$event_id, undef];
    };

    it 'tolerate a client returning nothing (e.g. a mock in app tests)' =>
      sub {
        my $silent = Mock::Sentry::Client->new;
        stub('Mock::Sentry::Client', $_, sub {return})
        for qw(capture_message capture_exception capture_event);
        my $scope = Sentry::Scope->get_current_scope->set_client($silent);

        is_deeply [
          [$scope->capture_message('nothing')],
          [$scope->capture_exception('nothing')],
          [$scope->capture_event({})],
          Sentry::Scope->get_isolation_scope->last_event_id,
        ],
        [[undef], [undef], [undef], undef];
      };

    it 'capture nothing with the client of an SDK not initialized' => sub {
      fresh_scopes();
      my $event_id = Sentry::Scope->get_current_scope->capture_message('no');

      is_deeply [ref Sentry::Scope->get_client, $event_id],
        ['Sentry::Client::NoOp', undef];
    };

    # Its NoOp client only stands in for the one init puts there
    it 'add breadcrumbs to the global scope with the client in effect' =>
      sub {
        fresh_scopes();
        Sentry::Scope->get_isolation_scope->set_client(Sentry::Client->new);
        my $global = Sentry::Scope->get_global_scope;
        $global->add_breadcrumb({ message => 'before init' });

        is_deeply [map { $_->{message} } $global->breadcrumbs->@*],
        ['before init'];
      };

    it 'never leave the global scope without client' => sub {
      fresh_scopes();
      my $global = Sentry::Scope->get_global_scope->set_client(undef);

      is ref $global->client, 'Sentry::Client::NoOp';
    };

    # Its own client, else the one in effect, as in sentry-javascript
    it 'capture with a client of their own, not the one in effect' => sub {
      my $own   = Mock::Sentry::Transport::HTTP->new;
      my $scope = Sentry::Scope->get_current_scope->clone->set_client(
        Sentry::Client->new(transport => $own));
      $scope->capture_message('own');
      Sentry::Scope->get_current_scope->capture_message('in effect');

      is_deeply [map { [map { $_->{message} } $_->events_sent->@*] } $own,
        $transport],
        [['own'], ['in effect']];
    };

    # Spec: foundations/trace-propagation/#strict-trace-continuation
    it 'continue traces as a client of their own allows' => sub {
      my $trace_id = '771a43a4192642f0b136d5159a501700';
      my $scope    = Sentry::Scope->get_current_scope->clone->set_client(
        Sentry::Client->new(
          options => { org_id => '7', strict_trace_continuation => 1 }
        )
      );
      $scope->continue_trace({
        'sentry-trace' => "$trace_id-b7ad6b7169203331-1",
        baggage        => "sentry-trace_id=$trace_id,sentry-org_id=42",
      });

      isnt $scope->propagation_context->trace_id->to_string, $trace_id;
    };

    it 'log why they do not continue an incoming trace' => sub {
      my $trace = '771a43a4192642f0b136d5159a501700-b7ad6b7169203331-1';
      my $scope = Sentry::Scope->get_current_scope->clone->set_client(
        Sentry::Client->new(
          options => { org_id => '7', strict_trace_continuation => 1 }
        )
      );
      my $log = debug_log_of {
        $scope->continue_trace($_) for { }
        , { 'sentry-trace' => 'invalid' },
          { 'sentry-trace' => $trace, baggage => 'sentry-org_id=42' };
      };

      is $log,
          '[Sentry::Tracing::PropagationContext] Not continuing the incoming'
        . " trace: invalid sentry-trace header: invalid\n"
        . '[Sentry::Tracing::PropagationContext] Not continuing the incoming'
        . " trace: trace of another organization: org_id 42, own 7\n";
    };

    it 'resolve the client from the current scope downwards' => sub {
      my $global         = Sentry::Scope->get_client;
      my $own            = Sentry::Client->new;
      my $from_isolation = Sentry::Scope->with_isolation_scope(sub ($scope) {
        $scope->set_client($own);
        return Sentry::Scope->get_client;
      });

      is_deeply [$from_isolation == $own,
        Sentry::Scope->get_client == $global],
        [1, 1];
    };

    # As in global destruction, when integrations' callbacks (e.g. of a
    # MongoDB client's DEMOLISH) still ask for the client
    it 'resolve the client of the global scope once none are in effect' =>
      sub {
        my $global = Sentry::Scope->get_global_scope->client;
        local $Sentry::Scope::Context::Frame;    ## no critic (Variables::ProhibitLocalVars)

        is(Sentry::Scope->get_client, $global);
      };

    it 'resolve a client also once perl destroyed the SDK\'s objects' => sub {
      is output_at_global_destruction(
        q{print "none\n" if !Sentry::Scope->get_client}), '';
    };
  };

  describe 'start_span() of a root span' => sub {
    my $transport;

    sub sampling ($root) {
      return [$root->sampled, $root->sample_rate, $root->sampling_method];
    }

    sub start (%options) {
      return Sentry::Scope->get_current_scope->start_span(
        { name => 'job', parent_span => undef, active => !!0, %options });
    }

    my $sent_root_spans = sub () {
      Sentry::Scope->get_client->flush;
      return $transport->root_spans;
    };

    before each => sub {
      fresh_scopes();
      $transport = Sentry::Transport::Memory->new;
      Sentry::Scope->get_global_scope->set_client(Sentry::Client->new(
        options => {
          traces_sample_rate   => 1,
          transport            => $transport,
          default_integrations => 0
        },
      ));
    };

    after each => sub {
      fresh_scopes();
    };

    it 'sends it in the scopes it was started in' => sub {
      my $root = Sentry::Scope->with_isolation_scope(sub ($isolation) {
        $isolation->set_attributes({ unit => 'isolation' });
        Sentry::Scope->get_current_scope->set_user({ id => 'current' });
        return start(name => 'started');
      });
      Sentry::Scope->get_current_scope->set_attributes({ unit => 'ending' });
      $root->end;

      my ($sent) = $sent_root_spans->()->@*;
      is_deeply [
        $sent->{name},
        map { $sent->{attributes}{$_}{value} } qw(unit user.id)
        ],
        ['started', 'isolation', 'current'];
    };

    for my $rate (1, 0) {
      it "releases its scopes when it ends (sample rate: $rate)" => sub {
        with_options(Sentry::Scope->get_client, traces_sample_rate => $rate);
        my ($root, @scopes);
        Sentry::Scope->with_isolation_scope(sub ($isolation) {
          @scopes = ($isolation, Sentry::Scope->get_current_scope);
          $root   = start(active => !!1);
        });
        Scalar::Util::weaken($_) for @scopes;
        my $alive = grep {defined} @scopes;
        $root->end;

        is_deeply [$alive, grep {defined} @scopes], [2];
      };
    }

    it 'samples with traces_sample_rate' => sub {
      is_deeply sampling(start()), [!!1, 1, 'client_rate'];
    };

    it 'inherits the sampling decision of an incoming trace' => sub {
      Sentry::Scope->get_isolation_scope->continue_trace({
        'sentry-trace' =>
          '771a43a4192642f0b136d5159a501700-b0e6f15b45c36b12-0'
      });

      is_deeply sampling(start()), [!!0, 0, 'inheritance'];
    };

    describe 'with traces_sampler' => sub {
      my @contexts;
      my $sample_with = sub ($rate) {
        with_options(
          Sentry::Scope->get_client,
          traces_sample_rate => undef,
          traces_sampler     => sub ($context) {
            push @contexts, $context;
            return $rate;
          }
        );
      };

      before each => sub { @contexts = () };

      it 'samples with its rate, over the parent decision' => sub {
        $sample_with->(1);
        Sentry::Scope->get_isolation_scope->continue_trace({
          'sentry-trace' =>
            '771a43a4192642f0b136d5159a501700-b0e6f15b45c36b12-0'
        });
        my $root = start(
          name             => 'GET /',
          attributes       => { 'sentry.op' => 'http.server' },
          sampling_context => { queue       => 'jobs' },
        );

        is_deeply [sampling($root), \@contexts],
          [
            [!!1, 1, 'client_sampler'],
            [{
              'sentry.op'                  => 'http.server',
              'sentry.segment.name.source' => 'custom',
              parent_sampled               => 0,
              parent_sample_rate           => undef,
              default_sample_rate          => 0,
              queue                        => 'jobs',
              transaction_context          => {
                name   => 'GET /',
                op     => 'http.server',
                source => 'custom',
                data   => {
                  'sentry.op'                  => 'http.server',
                  'sentry.segment.name.source' => 'custom'
                },
                parent_sampled => 0,
                parent_span_id => 'b0e6f15b45c36b12',
                trace_id       => '771a43a4192642f0b136d5159a501700',
              },
            }],
          ];
      };

      # https://develop.sentry.dev/sdk/telemetry/traces/#tracessampler:
      # booleans are deprecated for removal. Perl's true is the number 1.
      it
        'samples nothing for booleans and other non-numbers, with a warning' =>
        sub {
          my @results;
          my $stderr = stderr_of {
            for my $rate (JSON::PP::true, JSON::PP::false, !!1, !!0, 0, undef,
              'often', 2) {
              $sample_with->($rate);
              push @results, start()->sampled;
            }
          };

          is_deeply [
            \@results,
            [$stderr =~ /returned no number from 0 to 1[^\n]*: ([^\n]+)/g]
          ],
          [
            [!!0, !!0, !!1, !!0, !!0, !!0, !!0, !!0],
            # Repeated warnings are printed once a minute
            ['JSON::PP::Boolean', q(''), 'undef', q('often'), q('2')]
          ];
        };

      it 'samples nothing if it dies, counted as callback error' => sub {
        with_options(Sentry::Scope->get_client,
          traces_sampler => sub { die "broken\n" });
        my $root;
        my $stderr = stderr_of { $root = start() };
        $root->end;

        is_deeply [$root->sampled, $stderr, $transport->discarded_events],
          [
            !!0,
            "[Sentry] ERROR: traces_sampler failed, not sampling: broken\n",
            [{ reason => 'callback_error', category => 'span', quantity => 1 }]
          ];
      };
    };

    it 'sends the sample rate of the trace with its events' => sub {
      with_options(Sentry::Scope->get_client, traces_sample_rate => 0.75);
      srand 1;    # a sample_rand below 0.75
      Sentry::Scope->get_isolation_scope->set_new_propagation_context;
      my $root = start(active => !!1);
      Sentry::Scope->get_current_scope->capture_message('in the span');
      $root->end;
      Sentry::Scope->get_client->flush;

      my $sampling = { sample_rate => '0.75', sampled => 'true' };
      is_deeply [map { +{ $_->headers->{trace}->%{qw(sample_rate sampled)} } }
          $transport->envelopes->@*], [$sampling, $sampling];
    };

    it 'returns a span that is not recorded without a client' => sub {
      fresh_scopes();

      is_deeply [ref start(), start()->is_recording],
        ['Sentry::Tracing::NoopSpan', !!0];
    };
  };
};

runtests;
