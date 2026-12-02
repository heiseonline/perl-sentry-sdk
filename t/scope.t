use Mojo::Base -strict, -signatures;

use Mojo::File;
# curfile missing in Mojolicious@^8. The dependency shall not be updated for
# the time being. For this reason `curfile` is duplicated for now.
# use lib curfile->sibling('lib')->to_string;
# See https://github.com/mojolicious/mojo/blob/4093223cae00eb516e38f2226749d2963597cca3/lib/Mojo/File.pm#L36
use lib Mojo::File->new(Cwd::realpath((caller)[1]))->sibling('lib')->to_string;

use Capture::Tiny 'capture_stderr';
use Mojo::Util 'dumper';
use Sentry::Client;
use Sentry::Hub;
use Sentry::Hub::Scope;
use Sentry::Severity;
use Sentry::Tracing::Span;
use Sentry::Tracing::Transaction;
use Test::Exception;
use Test::Spec;

sub scope_state ($scope) {
  return {
    map { ($_ => scalar $scope->$_) }
      qw(breadcrumbs contexts error_event_processors event_processors extra
      fingerprint level span tags transaction_name user)
  };
}

describe 'Sentry::Hub::Scope' => sub {
  my $scope;
  my $span;
  my $tx;

  before each => sub {
    # Reset global event processors
    splice Sentry::Hub::Scope::get_global_event_processors()->@*, 0,
      Sentry::Hub::Scope::get_global_event_processors()->@*;

    $tx   = Sentry::Tracing::Transaction->new();
    $span = Sentry::Tracing::Span->new(
      { transaction => $tx, request => { url => 'http://example.com' } });
    $scope = Sentry::Hub::Scope->new({ span => $span });
  };

  describe 'apply_to_event()' => sub {

    it 'sets the request payload', sub {
      my $event = $scope->apply_to_event({});

      is_deeply $event->{request}, { url => 'http://example.com' };
    };

    it 'takes the request from the transaction of a child span' => sub {
      my $transaction = Sentry::Tracing::Transaction->new(
        request => { url => 'http://example.com/tx' });
      $scope->set_span($transaction->start_child({ op => 'child' }));

      my $event = $scope->apply_to_event({});

      is_deeply $event->{request}, { url => 'http://example.com/tx' };
    };

    it 'adds no request key without a request' => sub {
      $scope->set_span(Sentry::Tracing::Span->new);

      ok !exists $scope->apply_to_event({})->{request};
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
        $scope->set_level(Sentry::Severity->Warning);
        my $event
          = $scope->apply_to_event({ level => Sentry::Severity->Fatal });

        is $event->{level}, Sentry::Severity->Warning;
      };
    };
  };

  describe 'trace context' => sub {
    it 'is the one of the span' => sub {
      is_deeply $scope->apply_to_event({})->{contexts}{trace},
        $span->get_trace_context;
    };

    it 'comes from the propagation context without span' => sub {
      $scope->set_span(undef);
      my $context = $scope->propagation_context;

      is_deeply [
        $scope->apply_to_event({})->{contexts}{trace},
        map { /\A[0-9a-f]+\z/ ? length : 0 } $context->@{qw(trace_id span_id)}
        ],
        [$context, 32, 16];
    };

    it 'stays the same in copies of the scope' => sub {
      $scope->set_span(undef);
      my $clone = $scope->clone;

      is_deeply $clone->apply_to_event({})->{contexts}{trace},
        $scope->propagation_context;
    };

    it 'is replaced by set_new_propagation_context()' => sub {
      my $before = $scope->propagation_context;

      isnt $scope->set_new_propagation_context->propagation_context
        ->{trace_id}, $before->{trace_id};
    };

    it 'keeps the trace context of the event' => sub {
      my $event = $scope->apply_to_event({
        contexts => { trace => { trace_id => 1 } } });

      is_deeply $event->{contexts}{trace}, { trace_id => 1 };
    };
  };

  describe 'global event processors' => sub {
    it 'defaults to an empty array ref' => sub {
      is_deeply Sentry::Hub::Scope::get_global_event_processors, [];
    };

    it 'adds an event processor' => sub {
      my $processor = sub ($event, $hint = undef) {
        return undef;
      };
      Sentry::Hub::Scope::add_global_event_processor($processor);

      is_deeply Sentry::Hub::Scope::get_global_event_processors, [$processor];
    };

    it 'uses the global event processor' => sub {
      my $processor = sub ($event, $hint = undef) {
        $event->{foo} = 'bar';
        return $event;
      };
      Sentry::Hub::Scope::add_global_event_processor($processor);

      my $event
        = $scope->apply_to_event({ level => Sentry::Severity->Fatal });

      is $event->{foo}, 'bar';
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
      my $trace_id        = $scope->propagation_context->{trace_id};
      $scope->add_event_processor($processor);
      $scope->add_error_processor($error_processor);
      $scope->set_tag(foo => 'bar');
      $scope->set_extra(foo => 'bar');
      $scope->set_context(foo => {});
      $scope->set_user({ id => 1 });
      $scope->set_level('fatal');
      $scope->set_fingerprint(['fp']);
      $scope->set_transaction_name('tx');
      $scope->add_breadcrumb({ message => 'crumb' });

      $scope->clear;

      is_deeply [
        scope_state($scope),
        $scope->propagation_context->{trace_id} ne $trace_id
        ],
        [
          {
            breadcrumbs            => [],
            contexts               => {},
            error_event_processors => [$error_processor],
            event_processors       => [$processor],
            extra                  => {},
            fingerprint            => [],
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

  describe 'error processors' => sub {
    before each => sub {
      $scope->add_error_processor(
        sub ($event, $hint) {
          $event->{processed} = 1;
          return $event;
        }
      );
    };

    it 'process events with an exception' => sub {
      my $event = $scope->apply_to_event({ exception => { values => [] } });

      is $event->{processed}, 1;
    };

    it 'ignore other events' => sub {
      ok !exists $scope->apply_to_event({ message => 'foo' })->{processed};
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
        level       => Sentry::Severity->Warning,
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
          level       => Sentry::Severity->Warning,
          tags        => { tag => 'value' },
          user        => { id  => 1 },
        };
    };

    it 'ignores unknown keys' => sub {
      my $before = $scope->clone;
      my $stderr = capture_stderr {
        $scope->update({ unknown => 1, tags => { foo => 'bar' } })
      };
      like $stderr, qr/Ignoring unknown capture context key 'unknown'/;

      is_deeply [$scope->tags, { scope_state($scope)->%*, tags => {} }],
        [{ foo => 'bar' }, { scope_state($before)->%*, tags => {} }];
    };
  };

  describe 'add_breadcrumb' => sub {

    sub with_client_options (%options) {
      Sentry::Hub->get_current_hub->client(
        Sentry::Client->new(_options => \%options));
    }

    after each => sub {
      Sentry::Hub->get_current_hub->client(undef);
    };

    it 'limits breadcrumb items' => sub {
      local $ENV{SENTRY_MAX_BREADCRUMBS} = 2;

      $scope->add_breadcrumb({ message => 'foo' });
      $scope->add_breadcrumb({ message => 'bar' });
      $scope->add_breadcrumb({ message => 'baz' });

      is_deeply [map { $_->{message} } $scope->breadcrumbs->@*],
        [qw(bar baz)];
    };

    it 'limits breadcrumb items with the max_breadcrumbs option' => sub {
      local $ENV{SENTRY_MAX_BREADCRUMBS} = 2;
      with_client_options(max_breadcrumbs => 0);

      $scope->add_breadcrumb({ message => 'foo' });

      is_deeply $scope->breadcrumbs, [];
    };

    it 'adds a timestamp without changing the given breadcrumb' => sub {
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

    it 'drops the breadcrumb if before_breadcrumb dies' => sub {
      with_client_options(before_breadcrumb => sub { die "broken\n" });

      my $stderr
        = capture_stderr { $scope->add_breadcrumb({ message => 'foo' }) };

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
      $scope->add_breadcrumb({ message => 'crumb', timestamp => 1 });
    };

    it 'are copies of the breadcrumbs of the scope' => sub {
      my $event = $scope->apply_to_event({});
      $event->{breadcrumbs}[0]{message} = 'changed';

      is_deeply $scope->breadcrumbs, [{ message => 'crumb', timestamp => 1 }];
    };

    it 'are not attached to transactions' => sub {
      my $event = $scope->apply_to_event({ type => 'transaction' });

      ok !exists $event->{breadcrumbs};
    };
  };
};

runtests;
