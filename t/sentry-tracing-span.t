use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;
use Local::IncomingTrace qw(HEAD_PUBLIC_KEY);

use Local::Capture                  qw(debug_log_of stderr_of);
use Local::Fork                     qw(in_child);
use Scalar::Util                    qw(weaken);
use Sentry::Internal::Client::Cores ();
use Sentry::Internal::JSON          qw(encode_json false true);
use Sentry::SDK;
use Sentry::Internal::SpanStatus;
use Sentry::Internal::Tracing::PropagationContext;
use Sentry::Internal::TransactionSource;
use Sentry::Client::NoOp;
use Sentry::Scope;
use Sentry::Test;
use Sentry::Test::Clock;
use Sentry::Test::Ids;
use Sentry::Tracing::NoopSpan;
use Time::Piece ();

# Spans (span streaming, https://develop.sentry.dev/sdk/telemetry/spans/):
# starting them, their interface, what is sent of them and when

use constant EPOCH => 1_767_225_600;

# An id of another library, which stringifies to hex
package My::HexId {
  use overload '""' => sub ($self, @) {$$self}, fallback => 1;
  sub new ($class, $hex) { return bless \$hex, $class }
}

my ($sentry, $clock, $ids);

sub trace_id ($n) { Sentry::Test::Ids->trace_id($n) }
sub span_id  ($n) { Sentry::Test::Ids->span_id($n) }

# The spans sent, attributes as plain values, without those every span
# gets (see 'the attributes of every span')
use constant COMMON => {
  map { ($_ => 1) }
    qw(sentry.environment sentry.platform sentry.release sentry.sdk.name
    sentry.sdk.version sentry.trace_lifecycle os.name os.version
    process.runtime.name process.runtime.version server.address
    sentry.is_localhost)
};

sub sent (%args) {
  Sentry::SDK->flush;
  return [
    map {
      my $attributes = $_->{attributes};
      +{
        $_->%*,
        attributes => {
          map  { ($_ => $attributes->{$_}{value}) }
          grep { $args{all} || !COMMON->{$_} } keys $attributes->%*
        },
      }
    } $sentry->transport->spans->@*
  ];
}

# What a span ending after a second sends
sub span (%fields) {
  my %attributes = (delete $fields{attributes} // {})->%*;
  return {
    trace_id        => trace_id(1),
    status          => 'ok',
    is_segment      => false,
    start_timestamp => EPOCH,
    end_timestamp   => EPOCH + 1,
    %fields,
    attributes => {
      'sentry.origin'       => 'manual',
      'sentry.segment.id'   => span_id(1),
      'sentry.segment.name' => 'job',
      %attributes,
    },
  };
}

sub root (%fields) {
  my %attributes = (delete $fields{attributes} // {})->%*;
  return span(
    span_id    => span_id(1),
    name       => 'job',
    is_segment => true,
    %fields,
    attributes => { 'sentry.segment.name.source' => 'custom', %attributes },
  );
}

# Attributes of $count strings of 100,000 characters each
sub blobs ($count, $char = 'x') {
  return { map { ("blob.$_" => $char x 100_000) } 1 .. $count };
}

sub discarded () {
  return [sort { $a->{reason} cmp $b->{reason} } $sentry->discarded_events->@*];
}

describe 'Spans' => sub {
  before each => sub {
    srand 1;
    $clock  = Sentry::Test::Clock->freeze(EPOCH);
    $ids    = Sentry::Test::Ids->sequential;
    $sentry = Sentry::Test->start({
      release              => 'shop@1.0',
      traces_sample_rate   => 1,
      default_integrations => 0,
    })->reset;
  };

  after each => sub {
    Sentry::Test->stop;
    $clock->unfreeze;
    $ids->restore;
  };

  describe 'start_span' => sub {
    it 'starts a root span without active span, active by default' => sub {
      my $root   = Sentry::SDK->start_span({ name => 'job' });
      my $active = Sentry::SDK->get_current_span;
      $clock->advance(1);
      $root->end;

      is_deeply [$active == $root, Sentry::SDK->get_current_span, sent()],
        [!!1, undef, [root()]];
    };

    it 'starts children of the active span, which end before it' => sub {
      my $root = Sentry::SDK->start_span({
        name => 'job', attributes => { 'sentry.op' => 'task' }, });
      my $child = Sentry::SDK->start_span(
        { name => 'SELECT 1', attributes => { 'sentry.op' => 'db' } });
      $clock->advance(1);
      $child->end;
      $root->end;

      is_deeply sent(),
        [
          span(
            span_id        => span_id(2),
            parent_span_id => span_id(1),
            name           => 'SELECT 1',
            attributes     => { 'sentry.op' => 'db' },
          ),
          root(attributes => { 'sentry.op' => 'task' }),
        ];
    };

    it 'makes the span active before active again when it ends' => sub {
      my $root   = Sentry::SDK->start_span({ name => 'job' });
      my $child  = Sentry::SDK->start_span({ name => 'step' });
      my $during = Sentry::SDK->get_current_span;
      $child->end;
      is_deeply [$during == $child, Sentry::SDK->get_current_span == $root],
        [!!1, !!1];
    };

    it 'leaves an inactive span off the scope: spans then are siblings' =>
      sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        my $a    = Sentry::SDK->start_span({ name => 'a', active => !!0 });
        my $b    = Sentry::SDK->start_span({ name => 'b' });
        is_deeply [map { $_->parent_span_id } $a, $b],
        [$root->span_id, $root->span_id];
      };

    it 'warns of options it does not know' => sub {
      my $span;
      my $stderr = stderr_of {
        $span = Sentry::SDK->start_span({ name => 'job', atributes => {} })
      };
      is_deeply [ref $span, $stderr =~ /unknown options: atributes\b/],
        ['Sentry::Tracing::Span', !!1];
    };

    # The span is the one of a fork of that scope, which is not in effect
    it 'starts a child of the span of the scope it is called on, leaving'
      . ' that scope as it is' => sub {
        my $root  = Sentry::SDK->start_span({ name => 'job', active => !!0 });
        my $scope = Sentry::Scope->new;
        $scope->set_span($root);
        my $child = $scope->start_span({ name => 'step' });
        is_deeply [
          $child->parent_span_id, $scope->span == $root,
          Sentry::SDK->get_current_span
        ],
        [$root->span_id, !!1, undef];
      };

    it 'takes the parent given over the active span' => sub {
      my $root  = Sentry::SDK->start_span({ name => 'job' });
      my $other = Sentry::SDK->start_span({ name => 'other', active => !!0 });
      my $child = Sentry::SDK->start_span(
        { name => 'child', parent_span => $other, active => !!0 });
      $clock->advance(1);
      $_->end for $child, $other, $root;
      is_deeply sent(),
        [
          span(
            span_id        => span_id(3),
            parent_span_id => span_id(2),
            name           => 'child'
          ),
          span(
            span_id        => span_id(2),
            parent_span_id => span_id(1),
            name           => 'other'
          ),
          root(),
        ];
    };

    it 'starts a root span of a trace of its own with parent_span undef' =>
      sub {
        my $root  = Sentry::SDK->start_span({ name => 'job' });
        my $other = Sentry::SDK->start_span(
          { name => 'other', parent_span => undef, active => !!0 });
        is_deeply [
          $other->is_root_span,
          "@{[ $other->trace_id ]}" ne "@{[ $root->trace_id ]}"
        ],
        [!!1, !!1];
      };

    it 'sends links' => sub {
      my $previous = Sentry::SDK->start_span(
        { name => 'previous', parent_span => undef, active => !!0 });
      my $root = Sentry::SDK->start_span({
        name  => 'job',
        links => [{
          trace_id   => 'a' x 32,
          span_id    => 'b' x 16,
          attributes => { 'sentry.link.type' => 'previous_trace' },
        }],
      });
      $root->add_link($previous);
      $root->end;

      my ($sent) = grep { $_->{name} eq 'job' } sent()->@*;
      is_deeply $sent->{links},
        [
          {
            trace_id   => 'a' x 32,
            span_id    => 'b' x 16,
            attributes => {
              'sentry.link.type' =>
              { type => 'string', value => 'previous_trace' }
            },
          },
          {
            trace_id => "@{[ $previous->trace_id ]}",
            span_id  => "@{[ $previous->span_id ]}",
            sampled  => true,
          },
        ];
    };

    it 'sends only links with valid ids, as lowercase hex' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      my $log  = debug_log_of {
        $root->add_links([
          { trace_id => 'A' x 32,                 span_id => 'B' x 16 },
          { trace_id => My::HexId->new('c' x 32), span_id => 'd' x 16 },
          { trace_id => 'a' x 31,                 span_id => 'b' x 16 },
          { trace_id => 'a' x 32,                 span_id => '0' x 16 },
          { trace_id => 'a' x 32 },
          'no link',
        ]);
      };
      $root->end;

      my ($sent) = grep { $_->{name} eq 'job' } sent()->@*;
      is_deeply [$sent->{links}, [split /\n/, $log]],
        [
          [
            { trace_id => 'a' x 32, span_id => 'b' x 16 },
            { trace_id => 'c' x 32, span_id => 'd' x 16 },
          ],
          [
            map {"[Sentry::Tracing::Span] Ignored a link without valid ids: $_"}
            "trace_id @{['a' x 31]}, span_id @{['b' x 16]}",
            "trace_id @{['a' x 32]}, span_id @{['0' x 16]}",
            "trace_id @{['a' x 32]}, span_id undef",
            "no link",
          ]
        ];
    };
  };

  describe 'the interface of a span' => sub {
    it 'sets and removes attributes, status and name' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      $root->set_attribute('cart.items' => 3)
        ->set_attributes({ 'cart.id' => 'c1', 'cart.gift' => !!1 })
        ->remove_attribute('cart.id')
        ->set_attribute('cart.items' => undef)
        ->set_status(Sentry::Internal::SpanStatus::ERROR)
        ->set_name('checkout');
      is_deeply [$root->get_name, $root->get_status, $root->get_attributes],
        [
          'checkout', 'error',
          { 'cart.gift' => !!1, 'sentry.segment.name.source' => 'custom' }
        ];
    };

    it 'removes the name source of a root span, which then is custom' => sub {
      my $root = Sentry::SDK->start_span({ name => '/users' });
      $root->set_attribute('sentry.segment.name.source' => 'route')
        ->remove_attribute('sentry.segment.name.source');

      is_deeply $root->get_attributes,
        { 'sentry.segment.name.source' => 'custom' };
    };

    it 'ignores statuses other than ok and error, with a warning' => sub {
      my $root   = Sentry::SDK->start_span({ name => 'job' });
      my $stderr = stderr_of { $root->set_status('not_found') };
      is_deeply [$root->get_status, $root->has_status,
        $stderr =~ /ok or error/],
        ['ok', !!0, !!1];
    };

    it 'set_http_status() records the code, errors from 400 on' => sub {
      my $root     = Sentry::SDK->start_span({ name => 'job' });
      my @statuses = map {
        $root->set_http_status($_);
        [$root->get_status, $root->get_attribute('http.response.status_code')]
      } 200, 404, 503;
      is_deeply \@statuses, [['ok', 200], ['error', 404], ['error', 503]];
    };

    it 'end() takes an end time and ends once' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      $root->end(EPOCH + 1);
      $clock->advance(5);
      $root->end;
      is_deeply sent(), [root()];
    };

    it 'lasts what the monotonic clock says, whatever the wall clock shows' =>
      sub {
        my $root  = Sentry::SDK->start_span({ name => 'job' });
        my $child = Sentry::SDK->start_span({ name => 'SELECT 1' });
        $clock->advance(2)->set_wall_clock(EPOCH - 3600);
        $_->end for $child, $root;

        is_deeply [map { [$_->start_timestamp, $_->end_timestamp] } $root,
          $child],
        [[EPOCH, EPOCH + 2], [EPOCH, EPOCH + 2]];
      };

    it 'took longer than a number of milliseconds once more passed' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      my @took
        = map { $clock->advance($_); $root->took_longer_than(100) } 0.05, 0.1;
      is_deeply \@took, [!!0, !!1];
    };

    it 'ends by the wall clock once its start was set' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      $root->start_timestamp(EPOCH - 5);
      $clock->advance(1);
      $root->end;

      is_deeply [$root->start_timestamp, $root->end_timestamp],
        [EPOCH - 5, EPOCH + 1];
    };

    # Relay takes text only as RFC 3339: the bytes tell
    it 'sends times given as text or date and time objects as numbers' =>
      sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        $root->start_timestamp('' . EPOCH);
        $root->end(scalar Time::Piece->gmtime(EPOCH + 1));
        my $made = Sentry::Tracing::Span->new(start_timestamp => '' . EPOCH)
        ->end_timestamp('' . (EPOCH + 1));
        is encode_json([sent(), $made->start_timestamp, $made->end_timestamp]),
        encode_json([[root()], EPOCH, EPOCH + 1]);
      };

    it 'ignores times that are none, with a warning' => sub {
      my $root   = Sentry::SDK->start_span({ name => 'job' });
      my $stderr = stderr_of {
        $root->start_timestamp('yesterday');
        $clock->advance(1);
        $root->end('2026-01-01T00:00:09Z');
        Sentry::Tracing::Span->new(start_timestamp => 'now');
      };
      is_deeply [encode_json(sent()),
        [$stderr =~ /Ignoring the (\w+) of the span/g]],
        [encode_json([root()]), [qw(start end start)]];
    };

    it 'root_span() and name_source tell what the request is called' => sub {
      my $root  = Sentry::SDK->start_span({ name => 'GET /users/42' });
      my $child = Sentry::SDK->start_span({ name => 'SELECT 1' });
      Sentry::SDK->set_transaction_name('GET /users/:id',
        Sentry::Internal::TransactionSource::ROUTE);
      is_deeply [
        $child->root_span == $root, $root->get_name,
        $root->name_source,         $child->name_source
        ],
        [!!1, 'GET /users/:id', 'route', undef];
    };
  };

  describe 'spans ending late or out of order' => sub {
    it 'a child outliving its root still belongs to it' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      my $child
        = Sentry::SDK->start_span({ name => 'GET /a', active => !!0 });
      $clock->advance(1);
      $root->end;
      undef $root;
      $child->end;

      is_deeply sent(),
        [
          root(),
          span(
            span_id        => span_id(2),
            parent_span_id => span_id(1),
            name           => 'GET /a'
          ),
        ];
    };

    it 'a child of a root sampled out outliving it keeps its trace' => sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => 0 })->reset;
      my $root     = Sentry::SDK->start_span({ name => 'job' });
      my $expected = $root->to_trace_parent;
      my $child
        = Sentry::SDK->start_span({ name => 'GET /a', active => !!0 });
      $root->end;
      undef $root;

      is $child->to_trace_parent, $expected;
    };

    it 'sends the source of the name with the root span only' => sub {
      my $root  = Sentry::SDK->start_span({ name => 'job' });
      my $child = Sentry::SDK->start_span({
        name       => 'step',
        attributes => { 'sentry.segment.name.source' => 'route' }
      });
      $clock->advance(1);
      $_->end for $child, $root;

      is_deeply sent(),
        [
          span(
            span_id        => span_id(2),
            parent_span_id => span_id(1),
            name           => 'step'
          ),
          root(),
        ];
    };

    it 'leaves no ended span active when they end out of order' => sub {
      my $outer = Sentry::SDK->start_span({ name => 'outer' });
      my $root
        = Sentry::SDK->start_span({ name => 'job', parent_span => undef });
      my $child = Sentry::SDK->start_span({ name => 'step' });
      $root->end;
      my $after_root = Sentry::SDK->get_current_span;
      $child->end;

      is_deeply [$after_root == $child,
        Sentry::SDK->get_current_span == $outer],
        [!!1, !!1];
    };

    it 'leaves the scopes of a child never ended free' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      my ($span, $scope);
      Sentry::SDK->with_scope(sub ($current) {
        $span  = Sentry::SDK->start_span({ name => 'forgotten' });
        $scope = $current;
        weaken $_ for $span, $scope;
      });

      is_deeply [$span, $scope], [undef, undef];
    };
  };

# https://develop.sentry.dev/sdk/foundations/state-management/scopes/#current-scope:
# starting a span forks the current scope
  describe 'the current scope of an active span' => sub {
    my sub tags_of_events () {
      return [map { $_->{tags} // {} } $sentry->events->@*];
    }

    my sub current () { Sentry::SDK->get_current_scope }

    it 'is a fork: data set in the span ends with it' => sub {
      current->set_tag(before => 1);
      my $span = Sentry::SDK->start_span({ name => 'job' });
      current->set_tag(in => 1);
      Sentry::SDK->capture_message('in the span');
      $span->end;
      Sentry::SDK->capture_message('after the span');

      is_deeply tags_of_events(), [{ before => 1, in => 1 }, { before => 1 }];
    };

    it 'does not see what is set on the scope it forked meanwhile' => sub {
      my $parent = current;
      my $span   = Sentry::SDK->start_span({ name => 'job' });
      $parent->set_tag(late => 1);
      Sentry::SDK->capture_message('in the span');
      $span->end;
      Sentry::SDK->capture_message('after the span');

      is_deeply tags_of_events(), [{}, { late => 1 }];
    };

    it 'is forked again by a child, and in effect again once it ends' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      current->set_tag(root => 1);
      my $child = Sentry::SDK->start_span({ name => 'step' });
      current->set_tag(child => 1);
      Sentry::SDK->capture_message('in the child');
      $child->end;
      Sentry::SDK->capture_message('in the root');
      my $active = Sentry::SDK->get_current_span;
      $root->end;

      is_deeply [
        tags_of_events(),
        $active == $root,
        Sentry::SDK->get_current_span
        ],
        [[{ root => 1, child => 1 }, { root => 1 }], !!1, undef];
    };

    it 'is not made for an inactive span' => sub {
      my $before = current;
      my $span   = Sentry::SDK->start_span({ name => 'job', active => !!0 });

      is_deeply [current == $before, current->span], [!!1, undef];
    };

    it 'is left as it is where another span or block is in effect' => sub {
      my $outer = Sentry::SDK->start_span({ name => 'outer' });
      my $inner = Sentry::SDK->start_span({ name => 'inner' });
      current->set_tag(inner => 1);
      $outer->end;
      my ($in_inner, $inner_tags)
        = (Sentry::SDK->get_current_span, current->tags);
      $inner->end;

      is_deeply [
        $in_inner == $inner,           $inner_tags,
        Sentry::SDK->get_current_span, current->tags
        ],
        [!!1, { inner => 1 }, undef, {}];
    };

    it 'is replaced by the scope before once spans ending out of order'
      . ' have all ended' => sub {
        my $before = current;
        my $root   = Sentry::SDK->start_span({ name => 'job' });
        my $first  = Sentry::SDK->start_span({ name => 'first' });
        current->set_tag(first => 1);
        my $second = Sentry::SDK->start_span({ name => 'second' });
        $_->end for $first, $second;
        my $after_second = Sentry::SDK->get_current_span;
        $root->end;
        my $next = Sentry::SDK->start_span({ name => 'next job' });

        is_deeply [
          $after_second == $root, current == $before,
          $before->tags,          $next->is_root_span
        ],
        [!!1, !!0, {}, !!1];
      };

    # Its fork is gone with the callback's scopes: what was set there is
    # lost, the scope it forked is not
    it 'sends a child that started in a callback with the scope it forked'
      . ' once the callback returned' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        my $child;
        Sentry::Scope->bind_scopes(sub {
          current->set_user({ id => 'job' });
          $child = Sentry::SDK->start_span({ name => 'step' });
          current->set_user({ id => 'step' });
        })->();
        $clock->advance(1);
        $_->end for $child, $root;

        is_deeply sent(),
        [
          span(
            span_id        => span_id(2),
            parent_span_id => span_id(1),
            name           => 'step',
            attributes     => { 'user.id' => 'job' }
          ),
          root(attributes => { 'user.id' => 'job' }),
        ];
      };

    it 'ends in a block when the block ends, not before the span' => sub {
      my ($span, $in_block);
      Sentry::SDK->with_scope(sub ($scope) {
        $span = Sentry::SDK->start_span({ name => 'job' });
        current->set_tag(in => 1);
      });
      my $after_block = [Sentry::SDK->get_current_span, current->tags];
      $span->end;

      is_deeply $after_block, [undef, {}];
    };

    it 'no longer makes a span active that ended in a block' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      my $step = Sentry::SDK->start_span({ name => 'step' });
      Sentry::SDK->with_scope(sub ($) { $step->end });

      ok + (Sentry::SDK->get_current_span // 0) == $root;
    };

    it 'is the one of callbacks bound in the span, its span as long as it'
      . ' is active' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        my $step = Sentry::SDK->start_span({ name => 'step' });
        current->set_tag(step => 1);
        my $bound = Sentry::Scope->bind_scopes(sub {
          return [Sentry::SDK->get_current_span, current->tags];
        });
        my $while_active = $bound->();
        $step->end;
        my $after = $bound->();
        $root->end;

        is_deeply [
          $while_active->[0] == $step, $while_active->[1],
          $after->[0] == $root,        $after->[1]
        ],
        [!!1, { step => 1 }, !!1, { step => 1 }];
      };

    it 'sends the root span with the data of its fork' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      current->set_attributes({ in => 'root' });
      $clock->advance(1);
      $root->end;

      is_deeply sent(), [root(attributes => { in => 'root' })];
    };
  };

  describe 'spans that are not recorded' => sub {
    it 'are those of traces sampled out, counted when they end' => sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => 0 })->reset;
      my $root  = Sentry::SDK->start_span({ name => 'job' });
      my $child = Sentry::SDK->start_span({ name => 'step' });
      $child->set_attribute(a => 1)->set_name('other');
      $child->end;
      $root->end;
      is_deeply [
        ref $root,        ref $child,
        $child->get_name, $child->get_attributes,
        sent(),           discarded()
        ],
        [
          'Sentry::Tracing::NoopSpan', 'Sentry::Tracing::NoopSpan', '', {}, [],
          [{ reason => 'sample_rate', category => 'span', quantity => 2 }]
        ];
    };

    it 'name the errors in a root sampled out' => sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => 0 })->reset;
      Sentry::SDK->start_span({ name => 'nightly import' });
      Sentry::SDK->capture_message('failed');
      is $sentry->last_event->{transaction}, 'nightly import';
    };

    it 'pass on the negative decision' => sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => 0 })->reset;
      my $root = Sentry::SDK->start_span({ name => 'job' });
      like(Sentry::SDK->get_traceparent, qr/\A[0-9a-f]{32}-[0-9a-f]{16}-0\z/);
    };

    it 'are counted for nothing while tracing is disabled' => sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => undef })->reset;
      Sentry::SDK->start_span({ name => 'job' })->end;
      is_deeply [sent(), discarded()], [[], []];
    };

    it 'are those matching ignore_spans: children of an ignored span become'
      . ' its parent\'s' => sub {
        $sentry = Sentry::Test->start({
          traces_sample_rate   => 1,
          default_integrations => 0,
          ignore_spans         =>
          ['health', { attributes => { 'sentry.op' => 'cache' } }],
        })->reset;
        my $root    = Sentry::SDK->start_span({ name => 'job' });
        my $ignored = Sentry::SDK->start_span(
          { name => 'get', attributes => { 'sentry.op' => 'cache' } });
        my $child      = Sentry::SDK->start_span({ name => 'SELECT 1' });
        my $propagated = Sentry::SDK->get_traceparent;
        $clock->advance(1);
        $_->end for $child, $ignored, $root;

        is_deeply [sent(), $propagated, discarded()],
        [
          [
            span(
              span_id        => span_id(2),
              parent_span_id => span_id(1),
              name           => 'SELECT 1'
            ),
            root(),
          ],
          join('-', trace_id(1), span_id(2), 1),
          [{ reason => 'ignored', category => 'span', quantity => 1 }]
        ];
      };

    # What refers to them keeps them: children not dropped, their ids in
    # events, logs and outgoing requests
    it 'are children dropped before they end, if nothing refers to them' =>
      sub {
        my $root  = Sentry::SDK->start_span({ name => 'job' });
        my $list  = Sentry::SDK->start_span({ name => 'list' });
        my $row   = Sentry::SDK->start_span({ name => 'row' });
        my $quick = Sentry::SDK->start_span({ name => 'partial' });
        $quick->drop('ignored')->end;
        $row->drop('ignored')->end;
        my $busy  = Sentry::SDK->start_span({ name => 'busy' });
        my $query = Sentry::SDK->start_span({ name => 'SELECT 1' });
        $query->end;
        $busy->drop('ignored')->end;
        my $called = Sentry::SDK->start_span({ name => 'called' });
        my $header = Sentry::SDK->get_traceparent;
        $called->drop('ignored')->end;
        $list->end;
        $root->end;

        is_deeply [
          (map { $_->has_dependents } $root, $list, $busy, $called, $query),
          (map { $_->drop_reason } $row, $quick, $busy, $called),
          [map { $_->{name} } sent()->@*],
          discarded(),
        ],
        [
          !!1, !!1, !!1, !!1, !!0, 'ignored', 'ignored', undef, undef,
          ['SELECT 1', 'busy', 'called', 'list', 'job'],
          [{ reason => 'ignored', category => 'span', quantity => 2 }]
        ];
      };

    it 'of an ignored root span pass on a negative decision' => sub {
      $sentry = Sentry::Test->start({
        traces_sample_rate => 1, ignore_spans => ['health'] })->reset;
      my $root = Sentry::SDK->start_span({ name => 'health' });
      my $dsc  = $root->dynamic_sampling_context(
        Sentry::Internal::Client::Cores->current);
      is_deeply [Sentry::SDK->get_traceparent, $dsc->{sampled}],
        [join('-', trace_id(1), span_id(1), 0), 'false'];
    };

    it 'of a root span ignored in an incoming sampled trace pass on a'
      . ' negative decision' => sub {
        $sentry = Sentry::Test->start({
          traces_sample_rate => 1, ignore_spans => ['health'] })->reset;
        my @propagated = Sentry::SDK->continue_trace(
          {
            'sentry-trace' => trace_id(7) . '-' . span_id(7) . '-1',
            baggage        => 'sentry-trace_id='
            . trace_id(7)
            . ',sentry-sample_rate=0.5,sentry-sample_rand=0.25'
            . ',sentry-sampled=true,sentry-public_key='
            . HEAD_PUBLIC_KEY,
          },
          sub ($) {
            Sentry::SDK->start_span({ name => 'health' });
            return Sentry::Scope->trace_propagation;
          }
        );
        is_deeply \@propagated,
        [
          join('-', trace_id(7), span_id(1), 0),
          {
            trace_id    => trace_id(7),
            sample_rate => '0.5',
            sample_rand => '0.25',
            sampled     => 'false',
            public_key  => HEAD_PUBLIC_KEY,
          }
        ];
      };

    it 'are those of an ignored root span, each counted' => sub {
      $sentry = Sentry::Test->start({
        traces_sample_rate => 1, ignore_spans => [qr/\Ahealth/], })->reset;
      my $root  = Sentry::SDK->start_span({ name => 'health check' });
      my $child = Sentry::SDK->start_span({ name => 'SELECT 1' });
      $_->end for $child, $root;
      is_deeply [sent(), discarded()],
        [[], [{ reason => 'ignored', category => 'span', quantity => 2 }]];
    };
  };

  # For decisions on what is known only later than the start, e.g. the run
  # mode of a request: its spans wait in the buffer until it ends
  describe 'ignoring the root span later' => sub {
    it 'drops it with the children not sent yet, each counted' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      Sentry::SDK->start_span({ name => 'before' })->end;
      my $open = Sentry::SDK->start_span({ name => 'open' });
      Sentry::SDK->ignore_current_request;
      my $after = Sentry::SDK->start_span({ name => 'after' });
      $_->end for $after, $open, $root;

      is_deeply [sent(), discarded()],
        [[], [{ reason => 'ignored', category => 'span', quantity => 4 }]];
    };

    # Callees would record spans whose parents never arrive
    it 'passes on a negative decision from then on, also from spans started'
      . ' before' => sub {
        my $root   = Sentry::SDK->start_span({ name => 'job' });
        my $open   = Sentry::SDK->start_span({ name => 'open' });
        my @before = Sentry::Scope->trace_propagation;
        Sentry::SDK->ignore_current_request;
        my $after   = Sentry::SDK->start_span({ name => 'after' });
        my @after   = Sentry::Scope->trace_propagation;
        my $of_open = $open->to_trace_parent;
        my $of_root = $root->to_trace_parent;
        $_->end for $after, $open, $root;

        my %context = (
          environment => 'production',
          release     => 'shop@1.0',
          sample_rand =>
          sprintf('%.6f', $root->propagation_context->sample_rand),
          sample_rate => '1',
          trace_id    => trace_id(1),
          transaction => 'job',
        );
        is_deeply [\@before, \@after, $of_open, $of_root],
        [
          [
            join('-', trace_id(1), span_id(2), 1),
            { %context, sampled => 'true' }
          ],
          [
            join('-', trace_id(1), span_id(2), 0),
            { %context, sampled => 'false' }
          ],
          join('-', trace_id(1), span_id(2), 0),
          join('-', trace_id(1), span_id(1), 0),
        ];
      };

    it 'passes on a negative decision in an incoming trace, also with the'
      . ' errors captured then' => sub {
        my @propagated = Sentry::SDK->continue_trace(
          {
            'sentry-trace' => trace_id(7) . '-' . span_id(7) . '-1',
            baggage        => 'sentry-trace_id='
            . trace_id(7)
            . ',sentry-sample_rate=0.5,sentry-sample_rand=0.25'
            . ',sentry-sampled=true,sentry-public_key='
            . HEAD_PUBLIC_KEY,
          },
          sub ($) {
            my $root = Sentry::SDK->start_span({ name => 'job' });
            Sentry::SDK->ignore_current_request;
            Sentry::SDK->capture_message('failed');
            my @propagated = Sentry::Scope->trace_propagation;
            $root->end;
            return @propagated;
          }
        );

        my %context = (
          trace_id    => trace_id(7),
          sample_rate => '0.5',
          sample_rand => '0.25',
          sampled     => 'false',
          public_key  => HEAD_PUBLIC_KEY,
        );
        is_deeply [\@propagated, $sentry->envelopes->[0]->headers->{trace}],
        [[join('-', trace_id(7), span_id(1), 0), \%context], \%context];
      };

    it 'leaves the decision of other root spans of the trace' => sub {
      my ($sample_rand, @propagated) = Sentry::SDK->continue_trace(
        { 'sentry-trace' => trace_id(7) . '-' . span_id(7) . '-1' },
        sub ($) {
          my $ignored = Sentry::SDK->start_span({ name => 'job' });
          $ignored->ignore;
          Sentry::Scope->trace_propagation;
          $ignored->end;
          my $other      = Sentry::SDK->start_span({ name => 'other' });
          my @propagated = Sentry::Scope->trace_propagation;
          $other->end;
          return ($other->propagation_context->sample_rand, @propagated);
        }
      );

      is_deeply \@propagated,
        [
          join('-', trace_id(7), span_id(2), 1),
          {
            environment => 'production',
            release     => 'shop@1.0',
            sample_rand => sprintf('%.6f', $sample_rand),
            sample_rate => '1',
            sampled     => 'true',
            trace_id    => trace_id(7),
            transaction => 'job',
          }
        ];
    };

    it 'cannot recall children sent already: drops the rest' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      $clock->advance(1);
      Sentry::SDK->start_span({ name => 'sent' })->end;
      $clock->advance(5);
      $clock->run_due;
      Sentry::SDK->start_span({ name => 'buffered' })->end;
      $root->ignore;
      $root->end;

      is_deeply [sent(), discarded()],
        [
          [
            span(
              span_id         => span_id(2),
              parent_span_id  => span_id(1),
              name            => 'sent',
              start_timestamp => EPOCH + 1,
              end_timestamp   => EPOCH + 1,
            )
          ],
          [{ reason => 'ignored', category => 'span', quantity => 2 }]
        ];
    };

    it 'leaves the spans of other root spans of the trace' => sub {
      Sentry::SDK->continue_trace(
        { 'sentry-trace' => trace_id(7) . '-' . span_id(7) . '-1' },
        sub ($) {
          my $first
            = Sentry::SDK->start_span({ name => 'job', active => !!0 });
          my $second
            = Sentry::SDK->start_span({ name => 'other', active => !!0 });
          Sentry::SDK->start_span({ name => 'step', parent_span => $second })
            ->end;
          $clock->advance(1);
          $second->ignore;
          $_->end for $second, $first;
        }
      );

      is_deeply [sent(), discarded()],
        [
          [root(trace_id => trace_id(7), parent_span_id => span_id(7))],
          [{ reason => 'ignored', category => 'span', quantity => 2 }]
        ];
    };

    it 'is for root spans only' => sub {
      my $root   = Sentry::SDK->start_span({ name => 'job' });
      my $child  = Sentry::SDK->start_span({ name => 'step' });
      my $stderr = stderr_of { $child->ignore };
      $clock->advance(1);
      $_->end for $child, $root;

      is_deeply [sent(), $stderr],
        [
          [
            span(
              span_id        => span_id(2),
              parent_span_id => span_id(1),
              name           => 'step'
            ),
            root(),
          ],
          "[Sentry] WARNING: Only root spans can be ignored once started\n"
        ];
    };

    it 'drops in a forked child the spans the child buffered' => sub {
      my $root     = Sentry::SDK->start_span({ name => 'job' });
      my $in_child = in_child(sub {
        Sentry::SDK->start_span({ name => 'in the child' })->end;
        $root->ignore;
        Sentry::SDK->flush;
        return [sent(), discarded()];
      });

      is_deeply $in_child,
        [[], [{ reason => 'ignored', category => 'span', quantity => 1 }]];
    };

    it 'changes nothing once the root span has ended' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      $clock->advance(1);
      $root->end;
      $root->ignore;

      is_deeply [sent(), discarded()], [[root()], []];
    };

    it 'leaves the spans to the client it ends with, if another one is'
      . ' current' => sub {
        my $root   = Sentry::SDK->start_span({ name => 'job' });
        my $stderr = stderr_of {
          Sentry::Scope->with_scope(sub ($scope) {
            $scope->set_client(Sentry::Client::NoOp->new);
            $root->ignore;
          });
        };
        $root->end;

        is_deeply [sent(), discarded(), $stderr],
        [[], [{ reason => 'ignored', category => 'span', quantity => 1 }], ''];
      };

    it 'changes nothing of spans not recorded or without root span' => sub {
      $sentry = Sentry::Test->start({ traces_sample_rate => 0 })->reset;
      Sentry::SDK->ignore_current_request;
      my $root = Sentry::SDK->start_span({ name => 'job' });
      Sentry::SDK->ignore_current_request;
      $root->end;

      is_deeply [sent(), discarded()],
        [[], [{ reason => 'sample_rate', category => 'span', quantity => 1 }]];
    };
  };

  describe 'sampling' => sub {
    it 'traces_sampler decides with name, trace and the attributes, also'
      . ' at the top level of its context' => sub {
        my @contexts;
        $sentry
        = Sentry::Test->start({
          traces_sampler => sub ($context) { push @contexts, $context; 0 }, })
        ->reset;
        Sentry::SDK->start_span(
          { name => 'job', attributes => { 'sentry.op' => 'task' } })->end;
        is_deeply [\@contexts, discarded()],
        [
          [{
            'sentry.op'                  => 'task',
            'sentry.segment.name.source' => 'custom',
            transaction_context          => {
              name   => 'job',
              op     => 'task',
              source => 'custom',
              data   => {
                'sentry.op'                  => 'task',
                'sentry.segment.name.source' => 'custom'
              },
              trace_id => trace_id(1),
            },
            parent_sampled      => undef,
            parent_sample_rate  => undef,
            default_sample_rate => 0,
          }],
          [{ reason => 'sample_rate', category => 'span', quantity => 1 }]
        ];
      };
  };

  describe 'what is sent' => sub {
    it 'the attributes of every span' => sub {
      Sentry::SDK->set_user({ id => 42, email => 'jane@example.com' });
      my $root  = Sentry::SDK->start_span({ name => 'job' });
      my $child = Sentry::SDK->start_span({ name => 'step' });
      $clock->advance(1);
      $_->end for $child, $root;
      my %common = (
        'sentry.environment'     => 'production',
        'sentry.platform'        => 'perl',
        'sentry.release'         => 'shop@1.0',
        'sentry.sdk.name'        => 'sentry.perl',
        'sentry.sdk.version'     => "$Sentry::SDK::VERSION",
        'sentry.trace_lifecycle' => 'stream',
        'sentry.is_localhost'    => false,
        'user.id'                => '42',
        'user.email'             => 'jane@example.com',
      );
      my @sent = sent(all => 1)->@*;
      is_deeply [
        map {
          my $attributes = $_->{attributes};
          +{ map { ($_ => $attributes->{$_}) } keys %common };
        } @sent
        ],
        [\%common, \%common];
    };

    # Spec: foundations/state-management/scopes/attributes/#scope-precedence
    it 'the attributes of the scopes, those of the span first' => sub {
      Sentry::SDK->get_global_scope->set_attributes({
        'app.a'               => 'global',
        'app.b'               => 'global',
        'sentry.release'      => 'r',
        'sentry.segment.name' => 'not the segment',
      });
      Sentry::SDK->set_attributes({ 'app.b' => 'isolation' });
      my $root = Sentry::SDK->start_span({ name => 'job' });
      Sentry::SDK->with_scope(sub ($scope) {
        $scope->set_attributes({
          'app.c' => 'current', 'app.d' => 'current' });
        Sentry::SDK->start_span(
          { name => 'step', attributes => { 'app.d' => 'span' } })->end;
      });
      $root->end;

      is_deeply [
        map {
          my $attributes = $_->{attributes};
          [map { $attributes->{$_} }
              qw(app.a app.b app.c app.d sentry.release sentry.segment.name)]
        } sent(all => 1)->@*
        ],
        [
          [qw(global isolation current span r job)],
          [qw(global isolation), undef, undef, 'r', 'job'],
        ];
    };

    it 'the server and the runtime on the root span' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      $root->end;
      my ($sent) = sent(all => 1)->@*;
      is_deeply [@{ $sent->{attributes} }
          {qw(server.address process.runtime.name process.runtime.version)}
        ],
        [
          Sentry::SDK->get_client->get_options->{server_name}, 'perl',
          sprintf('%vd', $^V)
        ];
    };

    # Tags are no attributes: those of streamed spans use Sentry's
    # conventions (Spec: telemetry/spans/#attribute-conventions); a tag
    # named like one would replace the SDK's value
    it 'known contexts of the scopes on the root span only, no tags' => sub {
      Sentry::SDK->set_tags({ shop => 'books', 'server.address' => 'spoof' });
      Sentry::SDK->set_context(response  => { status_code => 201 });
      Sentry::SDK->set_context(character => { name => 'Mighty Fighter' });
      my $root  = Sentry::SDK->start_span({ name => 'job' });
      my $child = Sentry::SDK->start_span({ name => 'step' });
      $clock->advance(1);
      $_->end for $child, $root;
      is_deeply sent(),
        [
          span(
            span_id        => span_id(2),
            parent_span_id => span_id(1),
            name           => 'step'
          ),
          root(
            attributes => {
              'http.response.status_code' => 201,
              'sentry.status_code'        => '201',
            }
          ),
        ];
    };

    it 'what integrations add in process_span' => sub {
      {

        package Local::Queue;
        use Sentry::Internal::Base 'Sentry::Integration::Base';
        sub setup_once ($self) { }

        sub process_span ($self, $span, $client) {
          $span->{attributes}{'messaging.destination.name'} = 'jobs'
            if $span->{is_segment};
          die "failing\n" if $span->{name} eq 'step';
        }
      }
      $sentry
        = Sentry::Test->start({
          traces_sample_rate => 1, integrations => [Local::Queue->new], })
        ->reset;
      my $root  = Sentry::SDK->start_span({ name => 'job' });
      my $child = Sentry::SDK->start_span({ name => 'step' });
      $clock->advance(1);
      my $stderr = stderr_of { $_->end for $child, $root };
      is_deeply [
        [map { $_->{attributes}{'messaging.destination.name'} } sent()->@*],
        $stderr
        ],
        [
          [undef, 'jobs'],
          '[Sentry] ERROR: Local::Queue failed to process the span, sending it'
          . " as it is: failing\n"
        ];
    };

    it 'attributes of every type, typed' => sub {
      my $root = Sentry::SDK->start_span({
        name       => 'job',
        attributes => {
          text   => 'a',
          count  => 3,
          ratio  => 0.5,
          flag   => true,
          native => !!1,
          list   => ['a', 'b']
        },
      });
      $root->end;
      my $attributes = $sentry->transport->spans->[0]{attributes};
      is_deeply [map { $attributes->{$_} }
          qw(text count ratio flag native list)],
        [
          { type => 'string',  value => 'a' },
          { type => 'integer', value => 3 },
          { type => 'double',  value => 0.5 },
          { type => 'boolean', value => true },
          $] >= 5.036
          ? { type => 'boolean', value => true }
          : { type => 'string',  value => '1' },
          { type => 'array', value => ['a', 'b'] },
        ];
    };

# https://develop.sentry.dev/sdk/foundations/client/data-collection/#user-set-data-and-scrubbing
    it 'the attributes the application set as it set them' => sub {
      my $root = Sentry::SDK->start_span(
        { name => 'job', attributes => { password => 'hunter2' } });
      $root->end;
      is sent()->[0]{attributes}{password}, 'hunter2';
    };

    # Relay rejects a span beyond its size limit whole; max_value_length is
    # for events
    it 'strings of attributes cut after 100,000 characters' => sub {
      $sentry = Sentry::Test->start({
        traces_sample_rate   => 1,
        default_integrations => 0,
        max_value_length     => 10,
      })->reset;
      my $long = 'x' x 100_001;
      my $root = Sentry::SDK->start_span({
        name       => 'nightly job',
        attributes => {
          text  => $long,
          most  => 'x' x 100_000,
          count => 12345678901234567,
          list  => [$long],
        },
      });
      $clock->advance(1);
      $root->end;
      is_deeply sent(),
        [
          root(
            name       => 'nightly job',
            attributes => {
              'sentry.segment.name' => 'nightly job',
              text                  => 'x' x 99_997 . '...',
              most                  => 'x' x 100_000,
              count                 => 12345678901234567,
              list                  => ['x' x 99_997 . '...'],
            }
          )
        ];
    };

    # Spec: foundations/envelopes/#size-limits, 1 MiB a span. Relay would
    # reject the envelope with all spans of the trace (too_large:span).
    describe 'beyond 1 MiB' => sub {

      # Of the span sent: its size as JSON, and its attributes, the strings
      # as their length and end
      my sub trimmed (%attributes) {
        $sentry = Sentry::Test->start({
          traces_sample_rate => 1, default_integrations => 0, })->reset;
        Sentry::SDK->start_span({ name => 'job', attributes => \%attributes })
          ->end;
        my ($root)
          = $sentry->envelopes->[0]->items->[0]->payload->{items}->@*;
        my $sent = sent()->[0]{attributes};
        return [
          length(encode_json($root)) <= 1_048_576,
          {
            map {
              my $value = $sent->{$_};
              ($_ => ref $value ? $value : [length $value, substr $value, -3])
            } grep { !/\Asentry\./ } keys $sent->%*
          }
        ];
      }

      it 'cuts its largest strings to the same length, the others stay' =>
        sub {
          my ($fits, $attributes)
          = trimmed(blobs(14)->%*, small => 'kept', medium => 'y' x 50_000)->@*;
          my %blob_lengths = map { ($attributes->{$_}[0] => 1) }
          grep {/\Ablob/} keys $attributes->%*;
          my ($length) = keys %blob_lengths;

          is_deeply [$fits, scalar keys %blob_lengths, $attributes],
          [
            !!1,
            1,
            {
              (map { ("blob.$_" => [$length, '...']) } 1 .. 14),
              small  => [4,      'ept'],
              medium => [50_000, 'yyy'],
            }
          ];
        };

      # JSON escapes them in 2 or 6 bytes
      it 'counts the bytes of escaped characters' => sub {
        my ($fits, $attributes)
          = trimmed(map { ("blob.$_" => qq{"\x01} x 50_000) } 1 .. 4)->@*;
        my ($length) = map { $_->[0] } values $attributes->%*;

        is_deeply [$fits, $length < 100_000, $attributes],
          [!!1, !!1, { map { ("blob.$_" => [$length, '...']) } 1 .. 4 }];
      };

      it 'counts the bytes of keys' => sub {
        my $key = 'k' x 300;
        my ($fits, $attributes)
          = trimmed(map { ("$key.$_" => 'v' x 1500) } 1 .. 600)->@*;

        is_deeply [$fits,
          scalar grep { $_->[0] < 1500 } values $attributes->%*],
          [!!1, 600];
      };

      it 'drops its largest lists if that is not enough' => sub {
        is_deeply trimmed(
          small => 'kept',
          map { ("list.$_" => [('z' x 1000) x 400]) } 1 .. 3
          ),
          [
            !!1,
            {
              small => [4, 'ept'],
              map { ("list.$_" => [('z' x 1000) x 400]) } 2 .. 3
            }
          ];
      };
    };

    describe 'before_send_span' => sub {
      it 'changes name, status and attributes, but cannot drop the span' =>
        sub {
          my @given;
          $sentry = Sentry::Test->start({
            traces_sample_rate => 1,
            before_send_span   => sub ($span, $hint) {
              push @given, $span->{name};
              return undef if $span->{name} eq 'step';
              return {
                name       => 'renamed',
                status     => 'error',
                attributes => { kept => 1 }
              };
            },
          })->reset;
          my $root  = Sentry::SDK->start_span({ name => 'job' });
          my $child = Sentry::SDK->start_span({ name => 'step' });
          $clock->advance(1);
          stderr_of { $_->end for $child, $root };
          is_deeply [\@given,
            [map { [$_->@{qw(name status attributes)}] } sent()->@*]],
          [
            ['step', 'job'],
            [
              ['step',    'ok',    span(name => 'step')->{attributes}],
              ['renamed', 'error', { kept => 1 }]
            ]
          ];
        };

      it 'that dies leaves the span as it was' => sub {
        $sentry = Sentry::Test->start({
          traces_sample_rate   => 1,
          default_integrations => 0,
          before_send_span     => sub { die "broken\n" },
        })->reset;
        my $root = Sentry::SDK->start_span({ name => 'job' });
        $clock->advance(1);
        stderr_of { $root->end };
        is_deeply sent(), [root()];
      };

      it 'gets links with cyclic attributes' => sub {
        $sentry = Sentry::Test->start({
          traces_sample_rate   => 1,
          default_integrations => 0,
          before_send_span     => sub ($span, $) {$span},
        })->reset;
        my %cyclic = (name => 'a');
        $cyclic{self} = \%cyclic;
        my $root = Sentry::SDK->start_span({
          name  => 'job',
          links => [{
            trace_id   => 'a' x 32,
            span_id    => 'b' x 16,
            attributes => { cyclic => \%cyclic }
          }],
        });
        local $SIG{ALRM} = sub { die "endless recursion\n" };
        alarm 5;
        my $ended = eval { $root->end; 1 };
        alarm 0;

        is_deeply [$ended, $sentry->spans->[0]{links}[0]{attributes}],
          [
            1,
            {
              cyclic => {
                type  => 'string',
                value => '{"name":"a","self":"[Circular ~]"}'
              }
            }
          ];
      };

      # Spec: telemetry/spans/#data-scrubbing ("a deep copy")
      it 'gets a deep copy: what it changes before dying stays out' => sub {
        $sentry = Sentry::Test->start({
          traces_sample_rate   => 1,
          default_integrations => 0,
          before_send_span     => sub ($span, $) {
            push $span->{attributes}{tags}->@*, 'leaked';
            $_->{attributes}{leaked} = 1 for $span->{links}->@*;
            die "broken\n";
          },
        })->reset;
        my $linked = { trace_id => 'a' x 32, span_id => 'b' x 16 };
        my $root   = Sentry::SDK->start_span({
          name       => 'job',
          attributes => { tags => ['a'] },
          links      => [{ %$linked, attributes => { kind => 'x' } }],
        });
        stderr_of { $root->end };

        my ($sent) = $sentry->spans->@*;
        is_deeply [$sent->{attributes}{tags}, $sent->{links}[0]{attributes}],
          [
            { type => 'array', value => ['a'] },
            { kind => { type => 'string', value => 'x' } }
          ];
      };
    };

    # See Sentry::Internal::Tracing::LegacyInsightsAttributes
    describe 'the attributes Insights reads' => sub {
      it 'are those of the span as sent, after before_send_span' => sub {
        $sentry = Sentry::Test->start({
          traces_sample_rate   => 1,
          default_integrations => 0,
          before_send_span     => sub ($span, $hint) {
            my %attributes = $span->{attributes}->%*;
            delete $attributes{'db.query.text'};
            return { attributes =>
                { %attributes, 'http.response.status_code' => 503 } };
          },
        })->reset;
        my $root = Sentry::SDK->start_span({
          name       => 'job',
          attributes => {
            'db.system.name'            => 'mysql',
            'db.query.text'             => 'SELECT * FROM secrets',
            'http.response.status_code' => 200,
          },
        });
        $clock->advance(1);
        $root->end;
        is_deeply sent(),
          [
            root(
              attributes => {
                'db.system.name'            => 'mysql',
                'http.response.status_code' => 503,
                'sentry.status_code'        => '503',
              }
            )
          ];
      };

      it 'leave those the application set' => sub {
        my $root = Sentry::SDK->start_span({
          name       => 'job',
          attributes => {
            'db.system.name'            => 'mysql',
            'db.query.text'             => 'SELECT * FROM orders',
            'sentry.domain'             => ',archive,',
            'http.response.status_code' => 200,
            'sentry.status_code'        => '204',
          },
        });
        $clock->advance(1);
        $root->end;
        is_deeply sent(),
          [
            root(
              attributes => {
                'db.system.name'            => 'mysql',
                'db.query.text'             => 'SELECT * FROM orders',
                'sentry.domain'             => ',archive,',
                'http.response.status_code' => 200,
                'sentry.status_code'        => '204',
              }
            )
          ];
      };
    };

    describe 'the envelopes' => sub {
      it 'carry the spans of one trace, with its dynamic sampling context' =>
        sub {
          my $root = Sentry::SDK->start_span({ name => 'job' });
          Sentry::SDK->start_span({ name => 'step' })->end;
          $root->end;
          my @envelopes = $sentry->envelopes->@*;
          is_deeply [
            map { [$_->headers->{trace}, map { $_->type } $_->items->@*] }
            @envelopes
          ],
          [[
            {
              environment => 'production',
              release     => 'shop@1.0',
              sample_rand =>
              sprintf('%.6f', $root->propagation_context->sample_rand),
              sample_rate => '1',
              sampled     => 'true',
              trace_id    => trace_id(1),
              transaction => 'job',
            },
            'span'
          ]];
        };

      it 'are sent when the root span ends, not before' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        Sentry::SDK->start_span({ name => 'step' })->end;
        my $before = scalar $sentry->envelopes->@*;
        $root->end;
        is_deeply [$before, scalar $sentry->envelopes->@*], [0, 1];
      };

      it 'name the spans after the root span\'s name at sending' => sub {
        my $root = Sentry::SDK->start_span({ name => 'GET /users/42' });
        Sentry::SDK->start_span({ name => 'step' })->end;
        Sentry::SDK->set_transaction_name('GET /users/:id',
          Sentry::Internal::TransactionSource::ROUTE);
        $root->end;
        is_deeply [map { $_->{attributes}{'sentry.segment.name'} }
            sent()->@*], ['GET /users/:id', 'GET /users/:id'];
      };

      it 'hold at most 1000 spans' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        Sentry::SDK->start_span({ name => "step $_" })->end for 1 .. 1001;
        $root->end;
        is_deeply [map { $_->items->[0]->headers->{item_count} }
            $sentry->envelopes->@*], [1000, 2];
      };

      it 'of spans whose root has not ended go once about 1 MB wait' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        Sentry::SDK->start_span({ name => 'big', attributes => blobs(4) })
          ->end
          for 1 .. 3;
        is_deeply [map { $_->items->[0]->headers->{item_count} }
            $sentry->envelopes->@*], [2, 1];
      };

      # Spec: foundations/envelopes/#size-limits, 1 MiB a span item
      it 'hold about 1 MB at most' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        Sentry::SDK->start_span({ name => "step $_" })->end for 1 .. 3;
        Sentry::SDK->start_span({ name => 'big', attributes => blobs(6) })
          ->end;
        # 600 kB in UTF-8
        Sentry::SDK->start_span({
          name => 'bigger', attributes => blobs(2, "\x{20ac}"), })->end;
        # Cut to fit
        Sentry::SDK->start_span({ name => 'huge', attributes => blobs(20) })
          ->end;
        $root->end;
        is_deeply [
          map {
            my $item = $_->items->[0];
            [
              $item->headers->{item_count},
              length($item->serialize) <= 1_048_576
            ]
          } $sentry->envelopes->@*
          ],
          [[4, !!1], [1, !!1], [1, !!1], [1, !!1]];
      };

      # Strings below 1 kB stay whole: the span goes alone, as it is
      it 'hold a span cutting cannot fit alone, the others apart' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        Sentry::SDK->start_span({ name => 'step 1' })->end;
        Sentry::SDK->start_span({
          name       => 'many',
          attributes => { map { ("a.$_" => 'x' x 1020) } 1 .. 1000 }
        })->end;
        Sentry::SDK->start_span({ name => 'step 2' })->end;
        $root->end;

        is_deeply [
          map {
            my @spans = $_->items->[0]->payload->{items}->@*;
            [
              [map { $_->{name} } @spans],
              scalar grep {/\Aa\./} map { keys $_->{attributes}->%* } @spans
            ]
          } $sentry->envelopes->@*
          ],
          [[['step 1'], 0], [['many'], 1000], [['step 2', 'job'], 0]];
      };

      # The spans of a trace are named after their root when sent
      it 'hold about 1 MB also once the root got a longer name' => sub {
        my $root = Sentry::SDK->start_span({ name => 'GET /a' });
        Sentry::SDK->start_span(
          { name => 'step', attributes => { blob => 'x' x 4000 } })->end
          for 1 .. 200;
        $root->set_name('GET /' . 'y' x 2000);
        $root->end;

        is_deeply [grep { length($_->items->[0]->serialize) > 1_048_576 }
            $sentry->envelopes->@*], [];
      };

      it 'carry the incoming trace as it came, following its decision' =>
        sub {
          Sentry::SDK->continue_trace(
            {
              'sentry-trace' => trace_id(7) . '-' . span_id(7) . '-1',
              baggage        => 'sentry-trace_id='
              . trace_id(7)
              . ',sentry-sample_rate=0.5,sentry-sample_rand=0.25'
              . ',sentry-public_key='
              . HEAD_PUBLIC_KEY
              . ',sentry-transaction=GET%20%2F',
            },
            sub ($) {
              Sentry::SDK->start_span({ name => 'job' })->end;
            }
          );
          is_deeply $sentry->envelopes->[0]->headers->{trace},
          {
            trace_id    => trace_id(7),
            sample_rate => '0.5',
            sample_rand => '0.25',
            public_key  => HEAD_PUBLIC_KEY,
            transaction => 'GET /',
          };
        };

      it 'of spans whose root has not ended wait batch_flush_interval' =>
        sub {
          $sentry = Sentry::Test->start(
            { traces_sample_rate => 1, batch_flush_interval => 2 })->reset;
          my $root = Sentry::SDK->start_span({ name => 'job' });
          Sentry::SDK->start_span({ name => 'step' })->end;
          $clock->advance(1.9);
          my $early = $clock->run_due;
          $clock->advance(0.1);
          is_deeply [$early, $clock->run_due], [!!0, !!1];
        };

      it 'of spans whose root has not ended go once the oldest waited 5 s' =>
        sub {
          my $root = Sentry::SDK->start_span({ name => 'job' });
          Sentry::SDK->start_span({ name => 'step' })->end;
          $clock->advance(4.9);
          my $early = $clock->run_due;
          $clock->advance(0.1);
          my $due = $clock->run_due;
          is_deeply [$early, $due, scalar $sentry->envelopes->@*],
          [!!0, !!1, 1];
        };
    };

    it 'nothing once the client is closed' => sub {
      my $root = Sentry::SDK->start_span({ name => 'job' });
      Sentry::SDK->close;
      $root->end;
      is_deeply $sentry->transport->spans, [];
    };

    it 'by the process that started them: a forked child sends its own'
      . ' spans, not its copies of the parent\'s' => sub {
        my $root = Sentry::SDK->start_span({ name => 'job' });
        my $step = Sentry::SDK->start_span({ name => 'step', active => !!0 });
        $clock->advance(1);
        my $sent_by_child = in_child(sub {
          Sentry::SDK->start_span({ name => 'in the child' })->end;
          $_->end for $step, $root;
          return sent();
        });
        $_->end for $step, $root;

        is_deeply [$sent_by_child, sent()],
        [
          [
            span(
              span_id         => span_id(3),
              parent_span_id  => span_id(1),
              name            => 'in the child',
              start_timestamp => EPOCH + 1,
            )
          ],
          [
            span(
              span_id        => span_id(2),
              parent_span_id => span_id(1),
              name           => 'step'
            ),
            root(),
          ]
        ];
      };
  };
};

describe 'A root span recording nothing' => sub {
  it 'starts a trace of its own if given none' => sub {
    local $SIG{ALRM} = sub { die "no trace after 5 seconds\n" };
    alarm 5;
    my $root = Sentry::Tracing::NoopSpan->new(name => 'GET /');
    my @ids  = ($root->trace_id, $root->propagation_context->trace_id);
    alarm 0;

    is_deeply [map {"$_"} @ids], [("$ids[1]") x 2];
  };
};

describe 'join_trace()' => sub {
  my $trace = Sentry::Internal::Tracing::PropagationContext->new;

  it 'puts a root recording nothing in the trace given' => sub {
    my $root = Sentry::Tracing::NoopSpan->new(
      name                => 'GET /',
      propagation_context =>
        Sentry::Internal::Tracing::PropagationContext->new
    );

    is $root->join_trace($trace)->propagation_context, $trace;
  };

  it 'dies for a span that records' => sub {
    my $span = Sentry::Tracing::Span->new(name => 'GET /');

    like dies { $span->join_trace($trace) },
      qr/Only a root span that records nothing joins another trace/;
  };
};

runtests;
