use FindBin ();
use lib "$FindBin::RealBin/lib";
use Local::Spec;

use DBI;
use HTTP::Tiny;
use Sentry::Instrumentation;
use Sentry::SDK;
use Sentry::Test;

# In a trace sampled out (here: traces_sample_rate 0) the spans of
# instrumented calls are not recorded, yet the calls leave what is
# observable without them: their breadcrumbs, the trace headers passing
# the decision on, and one discarded span each in the client reports.

# HTTP::Tiny's socket code, replaced before the integration wraps it: the
# request as it would go out
my @Sent_headers;
{
  no warnings 'redefine';
  *HTTP::Tiny::_request = sub ($http, $method, $url, $args) {
    push @Sent_headers, { $args->{headers}->%* };
    return {
      url => $url,
      success => 1,
      status => 200,
      reason => 'OK',
      headers => { 'content-length' => 2 },
      content => 'ok',
      protocol => 'HTTP/1.1',
    };
  };
}

# Breadcrumbs as [type, category, message, data], without their timestamp
sub breadcrumbs() {
  return [
    map {
      [$_->@{qw(type category message data)}]
    } Sentry::SDK->get_isolation_scope->breadcrumbs->@*,
  ];
}

describe 'An instrumented call in a trace sampled out' => sub {
  my ($sentry, $root);

  before each => sub {
    @Sent_headers = ();
    $sentry = Sentry::Test->start({ traces_sample_rate => 0 });
    $sentry->reset;
    $root = Sentry::SDK->start_span({ name => 'job' });
  };

  after each => sub { Sentry::Test->stop };

  it 'of DBI records the breadcrumb and counts its span' => sub {
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {
      RaiseError => 1,
      PrintError => 0,
    });
    $dbh->do('CREATE TABLE t (id INTEGER)');
    my $sth = $dbh->prepare('SELECT id FROM t WHERE id = ?');
    $sth->execute(42);
    my $crumbs = breadcrumbs();
    $root->end;

    is_deeply [$crumbs, $sentry->discarded_events, $sentry->spans],
      [
        [
          ['query', 'query', 'CREATE TABLE t (id INTEGER)', undef],
          ['query', 'query', 'SELECT id FROM t WHERE id = ?', undef],
        ],
        [{ reason => 'sample_rate', category => 'span', quantity => 4 }],
        [],
      ];
  };

  it 'of HTTP::Tiny passes the decision on and counts its span' => sub {
    my $response = HTTP::Tiny->new->get(
      'http://api.example.com/items/1?token=secret',
    );
    my @trace = (Sentry::SDK->get_traceparent, Sentry::SDK->get_baggage);
    my $crumbs = breadcrumbs();
    $root->end;

    is_deeply
      [
        [map { [$_->@{qw(sentry-trace baggage)}] } @Sent_headers],
        scalar($trace[0] =~ /-0\z/),
        $crumbs,
        $sentry->discarded_events,
      ],
      [
        [[@trace]],
        !!1,
        [
          [
            'http',
            'http',
            undef,
            {
              url => 'http://api.example.com/items/1',
              'http.request.method' => 'GET',
              'http.query' => '?token=[Filtered]',
              'http.response.status_code' => 200,
              'http.response.body.size' => 2,
            },
          ],
        ],
        [{ reason => 'sample_rate', category => 'span', quantity => 2 }],
      ];
  };

  it 'does not call a span context given as code' => sub {
    my $calls = 0;
    Sentry::Instrumentation->new->in_span(
      sub {
        $calls++;
        { op => 'remote' };
      },
      sub ($) { 1 },
    );

    is $calls, 0;
  };

  it 'gives the code and on_finish a span that records nothing' => sub {
    my @spans;
    Sentry::Instrumentation->new->in_span(
      { op => 'remote', description => 'call' },
      sub ($span) { push @spans, $span },
      sub ($span, $error, @result) { push @spans, $span },
    );

    is_deeply [map { [ref $_, $_->is_recording] } @spans],
      [(['Sentry::Tracing::NoopSpan', !!0]) x 2];
  };
};

describe 'An instrumented call in a recorded span' => sub {
  after each => sub { Sentry::Test->stop };

  it 'is described by a span context given as code, called once' => sub {
    my $sentry = Sentry::Test->start({ traces_sample_rate => 1 });
    $sentry->reset;
    my $calls = 0;
    my $root = Sentry::SDK->start_span({ name => 'job' });
    Sentry::Instrumentation->new->in_span(
      sub {
        $calls++;
        return {
          op => 'remote',
          description => 'call',
          data => { peer => 'a' },
        };
      },
      sub ($) { 1 },
    );
    $root->end;

    is_deeply
      [
        $calls,
        map {
          [$_->{name}, $_->{attributes}{'sentry.op'}, $_->{attributes}{peer}]
        } $sentry->spans->@*,
      ],
      [
        1,
        [
          'call',
          { type => 'string', value => 'remote' },
          { type => 'string', value => 'a' },
        ],
        ['job', undef, undef],
      ];
  };
};

# A span matching ignore_spans stands in for its parent: the spans of calls
# in it are recorded as children of that parent, described in full
describe 'An instrumented call in an ignored span' => sub {
  after each => sub { Sentry::Test->stop };

  it 'is recorded with its data as a child of the span ignored stood in for' => sub {
    my $sentry = Sentry::Test->start({
      traces_sample_rate => 1,
      ignore_spans => ['ignored'],
    });
    $sentry->reset;
    my $root = Sentry::SDK->start_span({ name => 'job' });
    my $ignored = Sentry::SDK->start_span({ name => 'ignored' });
    Sentry::Instrumentation->new->in_span(
      { op => 'remote', description => 'call', data => { peer => 'a' } },
      sub ($) { 1 },
    );
    $ignored->end;
    $root->end;

    is_deeply
      [
        map {
          [$_->{name}, $_->{attributes}{peer}, $_->{parent_span_id}]
        } $sentry->spans->@*,
      ],
      [
        ['call', { type => 'string', value => 'a' }, $root->span_id->to_string],
        ['job', undef, undef],
      ];
  };
};

runtests;
