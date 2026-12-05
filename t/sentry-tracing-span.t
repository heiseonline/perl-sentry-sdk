use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use Capture::Tiny qw(capture_stderr);
use Sentry::Tracing::Span;
use Sentry::Tracing::Transaction;
use Test::More;
use Time::HiRes;

describe 'Sentry::Tracing::Span' => sub {
  my $span;

  before each => sub {
    $span = Sentry::Tracing::Span->new({
      transaction =>
        Sentry::Tracing::Transaction->new(name => 'my transaction'),
    });
  };

  describe 'start_child()' => sub {
    my $child_span;

    before each => sub {
      $span->start_child({
        op => 'sql.query', description => 'SELECT * FROM foo' });

      $child_span = $span->spans->[0];
    };

    it 'adds a child span' => sub {
      is scalar $span->spans->@*, 1;
      isa_ok $span->spans->[0], 'Sentry::Tracing::Span';
    };

    it 'sets the op' => sub {
      is $child_span->op, 'sql.query';
    };

    it 'sets the description' => sub {
      is $child_span->description, 'SELECT * FROM foo';
    };

    it 'sets the transaction to parents transaction' => sub {
      ok defined $child_span->transaction;
      is $child_span->transaction->name, 'my transaction';
    };
  };

  # A span context of the application with a key unknown to the SDK
  it 'leaves out unknown keys of span contexts, with a warning' => sub {
    my @children;
    my $stderr = capture_stderr {
      push @children,
        $span->start_child({ op => 'db', descripton => 'SELECT 1' })
        for 1 .. 2;
    };

    is_deeply [[map { [$_->op, exists $_->{descripton}] } @children],
      $stderr],
      [
        [['db', !!0], ['db', !!0]],
        "[Sentry] WARNING: Sentry::Tracing::Span: ignoring unknown arguments"
        . " descripton\n"
      ];
  };

  it 'generates random hex ids' => sub {
    my $other = Sentry::Tracing::Span->new;

    is_deeply [map { /\A[0-9a-f]+\z/ ? length : 0 } $span->span_id,
      $span->trace_id],
      [16, 32];
    isnt $other->trace_id, $span->trace_id;
  };

  it 'set_tag()' => sub {
    $span->set_tag('foo' => 'bar');
    $span->set_tag('bar' => 'baz');
    is_deeply $span->tags, { foo => 'bar', bar => 'baz' };
  };

  it 'set_http_status()' => sub {
    $span->set_http_status(200);
    is $span->status => 'ok';
  };

  it 'start_timestamp defaults to the creation time' => sub {
    my $before = Time::HiRes::time;
    ok(Sentry::Tracing::Span->new->start_timestamp >= $before);
  };

  it 'finish()' => sub {
    ok !defined $span->timestamp;
    $span->finish();
    ok defined $span->timestamp;
  };

  describe 'TO_JSON()' => sub {
    it 'sends db.system along with db.system.name' => sub {
      $span->set_data('db.system.name' => 'mysql');
      $span->set_data('db.namespace'   => 'shop');

      is_deeply $span->TO_JSON->{data},
        {
          'db.system.name' => 'mysql',
          'db.system'      => 'mysql',
          'db.namespace'   => 'shop',
        };
    };

    it 'keeps a db.system of its own' => sub {
      $span->set_data('db.system.name' => 'mariadb');
      $span->set_data('db.system'      => 'mysql');

      is_deeply $span->TO_JSON->{data},
        { 'db.system.name' => 'mariadb', 'db.system' => 'mysql' };
    };

    it 'leaves the data alone' => sub {
      $span->set_data('db.system.name' => 'mysql');
      $span->TO_JSON;

      is_deeply $span->data, { 'db.system.name' => 'mysql' };
    };
  };

  describe 'to_trace_parent()' => sub {
    before each => sub {
      $span->trace_id('traceid')->span_id('spanid');

    };

    it 'sampled' => sub {
      $span->sampled(1);

      is $span->to_trace_parent, 'traceid-spanid-1';
    };

    it 'not sampled' => sub {
      $span->sampled(0);

      is $span->to_trace_parent, 'traceid-spanid-0';
    };

    it 'no sampling decision' => sub {
      $span->sampled(undef);

      is $span->to_trace_parent, 'traceid-spanid';
    };
  };
};

runtests;
